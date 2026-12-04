//! The BYOK Assistant's request policy: where a key may be sent, how much is
//! sent, what the model is asked, and what its reply must look like.

use crate::model::{IntervalUnit, ReminderKind};
use crate::time::{self, Millis, DAY_MS, MINUTE_MS};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UrlAssessment {
    pub allowed: bool,
    pub cleartext_lan: bool,
    pub reason: Option<String>,
}

impl UrlAssessment {
    fn no(reason: &str) -> Self {
        Self { allowed: false, cleartext_lan: false, reason: Some(reason.to_string()) }
    }
}

fn is_loopback_or_rfc1918(host: &str) -> bool {
    let host = host.trim_matches(['[', ']']);
    if host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    let octets: Vec<u32> = match host.split('.').map(|part| part.parse::<u32>()).collect::<Result<Vec<_>, _>>() {
        Ok(octets) if octets.len() == 4 => octets,
        _ => return false,
    };
    if octets.iter().any(|octet| *octet > 255) {
        return false;
    }
    match (octets[0], octets[1]) {
        (127, _) | (10, _) | (192, 168) | (169, 254) => true,
        (172, second) if (16..=31).contains(&second) => true,
        _ => false,
    }
}

fn split_url(raw: &str) -> Result<(String, String, Option<u16>), UrlAssessment> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(UrlAssessment::no("Enter an endpoint base URL."));
    }
    if trimmed.contains(['\r', '\n', '\0']) {
        return Err(UrlAssessment::no("A URL cannot contain line breaks."));
    }
    let (scheme, rest) = match trimmed.split_once("://") {
        Some(parts) => parts,
        None => {
            return Err(UrlAssessment::no(
                "Enter a valid URL starting with https:// (or local http://).",
            ))
        }
    };
    let scheme = scheme.to_lowercase();
    let authority = match rest.find('/') {
        Some(index) => &rest[..index],
        None => rest,
    };
    if authority.contains('@') {
        return Err(UrlAssessment::no("Embedded credentials in URLs are not allowed."));
    }
    let (host, port) = match authority.rsplit_once(':') {
        Some((host, port)) if !port.is_empty() && port.chars().all(|c| c.is_ascii_digit()) => (
            host.to_string(),
            Some(
                port.parse::<u16>()
                    .map_err(|_| UrlAssessment::no("Endpoint port must be between 1 and 65535."))?,
            ),
        ),
        Some((_, port)) if !port.is_empty() => {
            return Err(UrlAssessment::no("Endpoint port must be between 1 and 65535."))
        }
        _ => (authority.to_string(), None),
    };
    if host.is_empty() {
        return Err(UrlAssessment::no(
            "Enter a valid URL starting with https:// (or local http://).",
        ));
    }
    if port == Some(0) {
        return Err(UrlAssessment::no("Endpoint port must be between 1 and 65535."));
    }
    Ok((scheme, host, port))
}

/// Decides whether a base URL may receive the person's API key.
///
/// HTTPS is allowed anywhere; cleartext is allowed only on loopback and
/// RFC1918 LAN addresses, where it is flagged so the UI can warn.
pub fn assess_endpoint(raw: &str) -> UrlAssessment {
    let (scheme, host, _) = match split_url(raw) {
        Ok(parts) => parts,
        Err(assessment) => return assessment,
    };
    match scheme.as_str() {
        "https" => UrlAssessment { allowed: true, cleartext_lan: false, reason: None },
        "http" if is_loopback_or_rfc1918(&host) => {
            UrlAssessment { allowed: true, cleartext_lan: true, reason: None }
        }
        "http" => UrlAssessment::no(
            "Cleartext http:// is blocked for public hosts. Use https:// or a loopback / RFC1918 LAN address.",
        ),
        _ => UrlAssessment::no("Only https:// remote or local http:// LAN endpoints are allowed."),
    }
}

/// The chat-completions URL for a validated base.
pub fn chat_completions_url(base: &str) -> Result<String, UrlAssessment> {
    let assessment = assess_endpoint(base);
    if !assessment.allowed {
        return Err(assessment);
    }
    let trimmed = base.trim().trim_end_matches('/');
    if trimmed.ends_with("/chat/completions") {
        Ok(trimmed.to_string())
    } else {
        Ok(format!("{trimmed}/chat/completions"))
    }
}

/// A header value that cannot smuggle CR/LF or control characters.
pub fn header_safe(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 8192
        && !value.chars().any(|c| c == '\r' || c == '\n' || c == '\0' || (c as u32) < 0x20)
}

/// Removes a credential from anything that may reach a log or an error card.
pub fn redact(secret: &str, text: &str) -> String {
    if secret.is_empty() {
        return text.to_string();
    }
    text.replace(secret, "[redacted]")
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RequestBudget {
    pub max_input_chars: usize,
    pub max_output_tokens: u32,
    pub timeout_ms: u64,
    pub attempts: u32,
}

impl Default for RequestBudget {
    fn default() -> Self {
        Self { max_input_chars: 2_000, max_output_tokens: 300, timeout_ms: 20_000, attempts: 3 }
    }
}

impl RequestBudget {
    pub fn accepts(&self, input: &str) -> bool {
        input.chars().count() <= self.max_input_chars
    }

    /// Exponential backoff with a ceiling, for 429 and 5xx replies.
    pub fn backoff_ms(&self, attempt: u32) -> u64 {
        (500u64 * 2u64.pow(attempt.min(4))).min(8_000)
    }

    pub fn retryable_status(status: u16) -> bool {
        status == 429 || (500..=599).contains(&status)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssistantMessage {
    pub role: String,
    pub content: String,
}

/// The scoped system prompt: turn one sentence into one reminder proposal.
pub const SYSTEM_PROMPT: &str = "You turn one sentence into one reminder. \
Reply with JSON only: {\"title\":string,\"kind\":\"one_shot_datetime\"|\"countdown\"|\"recurring\",\
\"in_minutes\":number|null,\"at\":\"HH:MM\"|null,\"day\":\"today\"|\"tomorrow\"|null,\
\"every\":{\"value\":number,\"unit\":\"minutes\"|\"hours\"|\"days\"|\"weeks\"|\"months\"}|null}. \
Never add advice, never answer anything else.";

pub fn build_messages(person_text: &str) -> Vec<AssistantMessage> {
    vec![
        AssistantMessage { role: "system".into(), content: SYSTEM_PROMPT.into() },
        AssistantMessage { role: "user".into(), content: person_text.trim().into() },
    ]
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssistantProposal {
    pub title: String,
    pub kind: ReminderKind,
    pub in_minutes: Option<u32>,
    pub at: Option<(u32, u32)>,
    pub day: Option<String>,
    pub every: Option<(u32, IntervalUnit)>,
}

/// Parses the model's JSON reply into a proposal, rejecting anything else.
pub fn parse_proposal(reply: &str) -> Result<AssistantProposal, String> {
    let trimmed = reply.trim();
    let start = trimmed.find('{').ok_or_else(|| "The assistant reply had no JSON object".to_string())?;
    let end = trimmed.rfind('}').ok_or_else(|| "The assistant reply had no JSON object".to_string())?;
    let value: serde_json::Value =
        serde_json::from_str(&trimmed[start..=end]).map_err(|_| "The assistant reply was not valid JSON".to_string())?;
    let object = value.as_object().ok_or_else(|| "The assistant reply was not an object".to_string())?;
    let title = object
        .get("title")
        .and_then(|value| value.as_str())
        .map(str::trim)
        .filter(|title| !title.is_empty() && title.chars().count() <= 200)
        .ok_or_else(|| "The assistant reply had no usable title".to_string())?
        .to_string();
    let kind = match object.get("kind").and_then(|value| value.as_str()) {
        Some("countdown") => ReminderKind::Countdown,
        Some("recurring") => ReminderKind::Recurring,
        _ => ReminderKind::OneShotDatetime,
    };
    let in_minutes = object.get("in_minutes").and_then(|value| value.as_u64()).map(|value| value as u32);
    let at = object
        .get("at")
        .and_then(|value| value.as_str())
        .and_then(|clock| {
            let (hour, minute) = clock.split_once(':')?;
            Some((hour.parse().ok()?, minute.parse().ok()?))
        })
        .filter(|(hour, minute)| *hour <= 23 && *minute <= 59);
    let day = object.get("day").and_then(|value| value.as_str()).map(str::to_string);
    let every = object.get("every").and_then(|value| {
        let object = value.as_object()?;
        let amount = object.get("value")?.as_u64()? as u32;
        let unit = match object.get("unit")?.as_str()? {
            "minutes" => IntervalUnit::Minutes,
            "hours" => IntervalUnit::Hours,
            "days" => IntervalUnit::Days,
            "weeks" => IntervalUnit::Weeks,
            "months" => IntervalUnit::Months,
            _ => return None,
        };
        Some((amount.max(1), unit))
    });
    Ok(AssistantProposal { title, kind, in_minutes, at, day, every })
}

/// Turns a proposal into a concrete trigger instant, or `None` when incomplete.
pub fn resolve_proposal(proposal: &AssistantProposal, now: Millis, offset_minutes: i32) -> Option<Millis> {
    if let Some(minutes) = proposal.in_minutes {
        return Some(now + minutes as i64 * MINUTE_MS);
    }
    let (hour, minute) = proposal.at?;
    let shift = match proposal.day.as_deref() {
        Some("tomorrow") => 1,
        _ => 0,
    };
    let day = time::day_index(now, offset_minutes) + shift;
    let candidate = time::instant_of(day, hour * 60 + minute, offset_minutes);
    Some(if shift == 0 && candidate <= now { candidate + DAY_MS } else { candidate })
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: Millis = 1_700_000_000_000;

    #[test]
    fn https_is_allowed_anywhere() {
        assert!(assess_endpoint("https://api.openai.com/v1").allowed);
        assert!(assess_endpoint("https://example.com").allowed);
    }

    #[test]
    fn cleartext_is_only_allowed_on_lan() {
        assert!(assess_endpoint("http://localhost:11434/v1").allowed);
        assert!(assess_endpoint("http://192.168.1.10:8080").allowed);
        assert!(assess_endpoint("http://10.1.2.3").allowed);
        assert!(assess_endpoint("http://172.16.5.4").allowed);
        assert!(!assess_endpoint("http://example.com").allowed);
        assert!(!assess_endpoint("http://8.8.8.8").allowed);
        assert!(assess_endpoint("http://192.168.0.9").cleartext_lan);
    }

    #[test]
    fn credentials_and_line_breaks_are_rejected() {
        assert!(!assess_endpoint("https://user:pass@example.com").allowed);
        assert!(!assess_endpoint("https://example.com\r\nX-Evil: 1").allowed);
        assert!(!assess_endpoint("ftp://example.com").allowed);
        assert!(!assess_endpoint("not a url").allowed);
        assert!(!assess_endpoint("https://example.com:0").allowed);
        assert!(!assess_endpoint("https://example.com:99999").allowed);
    }

    #[test]
    fn chat_url_appends_once() {
        assert_eq!(
            chat_completions_url("https://api.openai.com/v1").unwrap(),
            "https://api.openai.com/v1/chat/completions"
        );
        assert_eq!(
            chat_completions_url("https://api.openai.com/v1/chat/completions").unwrap(),
            "https://api.openai.com/v1/chat/completions"
        );
        assert!(chat_completions_url("http://example.com").is_err());
    }

    #[test]
    fn secrets_are_redacted_from_messages() {
        assert_eq!(redact("sk-123", "bad key sk-123 rejected"), "bad key [redacted] rejected");
    }

    #[test]
    fn header_values_reject_control_characters() {
        assert!(header_safe("Bearer abc"));
        assert!(!header_safe("Bearer abc\r\nX: y"));
        assert!(!header_safe(""));
    }

    #[test]
    fn proposals_parse_and_resolve() {
        let reply = r#"{"title":"call mum","kind":"one_shot_datetime","in_minutes":null,"at":"19:30","day":"today","every":null}"#;
        let proposal = parse_proposal(&format!("```json\n{reply}\n```")).unwrap();
        assert_eq!(proposal.title, "call mum");
        assert_eq!(time::minute_of_day(resolve_proposal(&proposal, NOW, 0).unwrap(), 0), 19 * 60 + 30);
        assert!(parse_proposal("no json here").is_err());
        assert!(parse_proposal(r#"{"title":""}"#).is_err());
    }

    #[test]
    fn budgets_cap_input_and_back_off() {
        let budget = RequestBudget::default();
        assert!(budget.accepts("short"));
        assert!(!budget.accepts(&"x".repeat(2001)));
        assert!(budget.backoff_ms(0) < budget.backoff_ms(1));
        assert_eq!(budget.backoff_ms(9), 8_000);
        assert!(RequestBudget::retryable_status(429));
        assert!(!RequestBudget::retryable_status(401));
    }

    #[test]
    fn the_prompt_is_scoped() {
        let messages = build_messages("  remind me to stretch  ");
        assert_eq!(messages[0].role, "system");
        assert!(messages[0].content.contains("JSON only"));
        assert_eq!(messages[1].content, "remind me to stretch");
    }
}
