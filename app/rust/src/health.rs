//! On-device health checks: why an alarm might not fire, and the OEM steps that
//! fix each cause, plus strict offline speech readiness.

use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize, Debug, Clone, Default, PartialEq, Eq)]
pub struct AlarmHealth {
    pub exact_alarm_permitted: bool,
    pub notifications_enabled: bool,
    pub battery_unrestricted: bool,
    pub manufacturer: String,
    pub sdk_int: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Severity {
    Info,
    Warning,
    Blocking,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HealthAction {
    RequestExactAlarm,
    OpenNotificationSettings,
    OpenBatterySettings,
    OpenOemGuide,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HealthFinding {
    pub code: &'static str,
    pub severity: Severity,
    pub title: String,
    pub body: String,
    pub action: Option<HealthAction>,
}

fn finding(
    code: &'static str,
    severity: Severity,
    title: &str,
    body: String,
    action: Option<HealthAction>,
) -> HealthFinding {
    HealthFinding { code, severity, title: title.to_string(), body, action }
}

/// Vendor steps that make background alarms reliable on the named phones.
///
/// Android does not guarantee delivery for apps a vendor's battery manager
/// freezes; these are the switches the vendors document.
pub fn oem_guidance(manufacturer: &str) -> Option<&'static str> {
    let key = manufacturer.trim().to_ascii_lowercase();
    Some(match key.as_str() {
        "xiaomi" | "redmi" | "poco" => {
            "In Settings > Apps > TooDoo, turn on Autostart, set Battery saver to No restrictions, \
             and lock the app in the recent-apps screen."
        }
        "oppo" | "realme" | "oneplus" => {
            "In Settings > Battery > App battery management, allow TooDoo to run in the background, \
             and turn off Smart power saving for it."
        }
        "vivo" | "iqoo" => {
            "In Settings > Battery > Background power consumption management, set TooDoo to allow \
             high background power usage, and enable auto-start."
        }
        "samsung" => {
            "In Settings > Battery > Background usage limits, remove TooDoo from Sleeping apps, \
             and turn off Put unused apps to sleep."
        }
        "huawei" | "honor" => {
            "In Settings > Battery > App launch, switch TooDoo to Manage manually with all three \
             toggles on."
        }
        "asus" => "In Mobile Manager > PowerMaster, allow TooDoo to auto-start and keep it running.",
        _ => return None,
    })
}

/// Every fix the banner should offer, worst first.
pub fn evaluate(health: &AlarmHealth) -> Vec<HealthFinding> {
    let mut findings = Vec::new();
    if health.sdk_int >= 31 && !health.exact_alarm_permitted {
        findings.push(finding(
            "exact_alarm_denied",
            Severity::Blocking,
            "Alarms may be delayed",
            "Android is holding alarms to save power. Allow Alarms & reminders so TooDoo can alert \
             on time."
                .to_string(),
            Some(HealthAction::RequestExactAlarm),
        ));
    }
    if !health.notifications_enabled {
        findings.push(finding(
            "notifications_off",
            Severity::Blocking,
            "Notifications are off",
            "TooDoo cannot show a reminder while its notifications are off.".to_string(),
            Some(HealthAction::OpenNotificationSettings),
        ));
    }
    if !health.battery_unrestricted {
        findings.push(finding(
            "battery_restricted",
            Severity::Warning,
            "Battery saver may stop reminders",
            "Set TooDoo to unrestricted battery use so a closed app can still fire an alarm."
                .to_string(),
            Some(HealthAction::OpenBatterySettings),
        ));
    }
    if let Some(guide) = oem_guidance(&health.manufacturer) {
        findings.push(finding(
            "oem_battery_manager",
            Severity::Info,
            &format!("{} also limits background apps", health.manufacturer.trim()),
            guide.to_string(),
            Some(HealthAction::OpenOemGuide),
        ));
    }
    findings.sort_by_key(|finding| match finding.severity {
        Severity::Blocking => 0,
        Severity::Warning => 1,
        Severity::Info => 2,
    });
    findings
}

/// The banner is shown for anything worse than an OEM tip.
pub fn banner_visible(findings: &[HealthFinding]) -> bool {
    findings.iter().any(|finding| finding.severity != Severity::Info)
}

// ------------------------------------------------------------------- speech

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SpeechReadiness {
    pub record_audio_permission: bool,
    pub on_device_available: bool,
    pub installed_offline_languages: Vec<String>,
    pub requested_language: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpeechBlocker {
    MissingPermission,
    MissingOfflineLanguagePack,
    NoOnDeviceRecognizer,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpeechProblem {
    pub blocker: SpeechBlocker,
    pub title: String,
    pub body: String,
    pub action: Option<&'static str>,
}

/// Strict mode: recognition must be on-device, the mic granted, and the
/// language pack installed. Audio never leaves the phone.
pub fn check_speech(readiness: &SpeechReadiness) -> Result<(), SpeechProblem> {
    if !readiness.record_audio_permission {
        return Err(SpeechProblem {
            blocker: SpeechBlocker::MissingPermission,
            title: "Microphone permission is off".into(),
            body: "TooDoo needs the microphone only while you hold the dictation button; audio is \
                   recognised on this phone and never uploaded."
                .into(),
            action: Some("Grant microphone access"),
        });
    }
    if !readiness.on_device_available {
        return Err(SpeechProblem {
            blocker: SpeechBlocker::NoOnDeviceRecognizer,
            title: "On-device dictation is unavailable".into(),
            body: "This phone has no offline speech recogniser. Install one from Play Store, or \
                   type the reminder instead. TooDoo will not send audio to a server."
                .into(),
            action: Some("Use typing instead"),
        });
    }
    let language = readiness.requested_language.trim().to_ascii_lowercase();
    let installed = readiness
        .installed_offline_languages
        .iter()
        .any(|pack| pack.trim().to_ascii_lowercase() == language);
    if !language.is_empty() && !installed {
        return Err(SpeechProblem {
            blocker: SpeechBlocker::MissingOfflineLanguagePack,
            title: "Offline language pack is missing".into(),
            body: format!(
                "Download the {language} offline pack in your phone's speech settings, then try again."
            ),
            action: Some("Open speech settings"),
        });
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn healthy() -> AlarmHealth {
        AlarmHealth {
            exact_alarm_permitted: true,
            notifications_enabled: true,
            battery_unrestricted: true,
            manufacturer: "Google".into(),
            sdk_int: 34,
        }
    }

    #[test]
    fn a_healthy_phone_shows_no_banner() {
        let findings = evaluate(&healthy());
        assert!(findings.is_empty());
        assert!(!banner_visible(&findings));
    }

    #[test]
    fn denied_exact_alarms_are_blocking_and_first() {
        let health = AlarmHealth { exact_alarm_permitted: false, battery_unrestricted: false, ..healthy() };
        let findings = evaluate(&health);
        assert_eq!(findings[0].code, "exact_alarm_denied");
        assert_eq!(findings[0].severity, Severity::Blocking);
        assert!(banner_visible(&findings));
    }

    #[test]
    fn exact_alarm_check_only_applies_from_api_31() {
        let health = AlarmHealth { exact_alarm_permitted: false, sdk_int: 30, ..healthy() };
        assert!(evaluate(&health).is_empty());
    }

    #[test]
    fn oem_tips_are_informational_only() {
        let health = AlarmHealth { manufacturer: "Xiaomi".into(), ..healthy() };
        let findings = evaluate(&health);
        assert_eq!(findings.len(), 1);
        assert_eq!(findings[0].severity, Severity::Info);
        assert!(!banner_visible(&findings));
        assert!(oem_guidance("Samsung").is_some());
        assert!(oem_guidance("Google").is_none());
    }

    #[test]
    fn missing_microphone_permission_has_a_recovery_prompt() {
        let problem = check_speech(&SpeechReadiness::default()).unwrap_err();
        assert_eq!(problem.blocker, SpeechBlocker::MissingPermission);
        assert!(problem.action.is_some());
    }

    #[test]
    fn missing_language_pack_is_named() {
        let readiness = SpeechReadiness {
            record_audio_permission: true,
            on_device_available: true,
            installed_offline_languages: vec!["en-US".into()],
            requested_language: "ms-MY".into(),
        };
        let problem = check_speech(&readiness).unwrap_err();
        assert_eq!(problem.blocker, SpeechBlocker::MissingOfflineLanguagePack);
        assert!(problem.body.contains("ms-my"));
    }

    #[test]
    fn strict_mode_refuses_without_an_on_device_recogniser() {
        let readiness = SpeechReadiness {
            record_audio_permission: true,
            on_device_available: false,
            installed_offline_languages: vec![],
            requested_language: "en-US".into(),
        };
        assert_eq!(
            check_speech(&readiness).unwrap_err().blocker,
            SpeechBlocker::NoOnDeviceRecognizer
        );
    }

    #[test]
    fn a_ready_phone_passes() {
        let readiness = SpeechReadiness {
            record_audio_permission: true,
            on_device_available: true,
            installed_offline_languages: vec!["en-US".into()],
            requested_language: "en-US".into(),
        };
        assert!(check_speech(&readiness).is_ok());
    }
}
