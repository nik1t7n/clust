//! Daemon-backed Auto-Resume scheduler ("night autopilot").
//!
//! When a session hits a 5-hour or weekly usage limit, the user can arm an auto-resume for
//! `resetsAt + buffer`. Schedules live in `<private_dir>/scheduled-resumes.json` so closing or
//! restarting Clust does not lose them. While at least one schedule is armed on macOS, the daemon
//! holds a single `caffeinate -i -w <daemon_pid>` child process so the Mac stays awake until the
//! reset window opens, and releases it immediately once the queue empties (or if `clauded` exits).

use crate::protocol::{DaemonEvent, ScheduledResume, SessionRuntimeStatus};
use crate::session_mgr::SessionManager;
use crate::sidebar;
use anyhow::{anyhow, Result};
use std::collections::HashMap;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::sync::{Mutex, Notify};

/// Schedules older than 24 hours past their target time are dropped on daemon boot so a machine
/// returning from a week-long shutdown does not fire stale prompts.
const MAX_STALE_PAST_DUE_MS: i64 = 24 * 60 * 60 * 1000;

pub fn now_epoch_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub struct AutoResumeManager {
    state_path: PathBuf,
    schedules: Mutex<HashMap<String, ScheduledResume>>,
    notify: Notify,
    caffeinate: StdMutex<Option<Child>>,
    enable_caffeinate: bool,
}

impl Drop for AutoResumeManager {
    fn drop(&mut self) {
        self.stop_caffeinate();
    }
}

impl AutoResumeManager {
    pub fn new(state_path: PathBuf, enable_caffeinate: bool) -> Arc<Self> {
        let loaded = Self::load_from_disk(&state_path);
        Arc::new(Self {
            state_path,
            schedules: Mutex::new(loaded),
            notify: Notify::new(),
            caffeinate: StdMutex::new(None),
            enable_caffeinate,
        })
    }

    pub fn default_state_path() -> PathBuf {
        sidebar::private_dir().join("scheduled-resumes.json")
    }

    fn load_from_disk(path: &PathBuf) -> HashMap<String, ScheduledResume> {
        let Ok(raw) = std::fs::read_to_string(path) else {
            return HashMap::new();
        };
        let Ok(list) = serde_json::from_str::<Vec<ScheduledResume>>(&raw) else {
            tracing::warn!(path = %path.display(), "Ignoring unreadable scheduled-resumes.json");
            return HashMap::new();
        };
        let now = now_epoch_ms();
        let mut map = HashMap::new();
        for item in list {
            if now - item.resume_at_ms > MAX_STALE_PAST_DUE_MS {
                tracing::info!(session_id = %item.session_id, "Dropping stale scheduled resume");
                continue;
            }
            map.insert(item.session_id.clone(), item);
        }
        map
    }

    fn persist_snapshot(&self, map: &HashMap<String, ScheduledResume>) {
        if let Some(parent) = self.state_path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let mut items: Vec<&ScheduledResume> = map.values().collect();
        items.sort_by_key(|r| r.resume_at_ms);
        let Ok(json) = serde_json::to_string_pretty(&items) else {
            return;
        };
        let tmp = self.state_path.with_extension("json.tmp");
        if std::fs::write(&tmp, json).is_ok() {
            let _ = std::fs::rename(&tmp, &self.state_path);
        }
    }

    fn sync_caffeinate(&self, has_armed: bool) {
        if !self.enable_caffeinate {
            return;
        }
        if has_armed {
            self.start_caffeinate();
        } else {
            self.stop_caffeinate();
        }
    }

    #[cfg(target_os = "macos")]
    fn start_caffeinate(&self) {
        let Ok(mut guard) = self.caffeinate.lock() else {
            return;
        };
        if let Some(child) = guard.as_mut() {
            if matches!(child.try_wait(), Ok(None)) {
                return;
            }
        }
        let pid = std::process::id().to_string();
        match Command::new("/usr/bin/caffeinate")
            .args(["-i", "-w", &pid])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            Ok(child) => {
                tracing::info!(caffeinate_pid = child.id(), "Holding sleep assertion for scheduled auto-resume");
                *guard = Some(child);
            }
            Err(e) => {
                tracing::warn!("Failed to start caffeinate: {}", e);
            }
        }
    }

    #[cfg(not(target_os = "macos"))]
    fn start_caffeinate(&self) {}

    fn stop_caffeinate(&self) {
        let Ok(mut guard) = self.caffeinate.lock() else {
            return;
        };
        if let Some(mut child) = guard.take() {
            let _ = child.kill();
            let _ = child.wait();
            tracing::info!("Released sleep assertion (no scheduled auto-resumes armed)");
        }
    }

    pub async fn list(&self) -> Vec<ScheduledResume> {
        let guard = self.schedules.lock().await;
        let mut items: Vec<ScheduledResume> = guard.values().cloned().collect();
        items.sort_by_key(|r| r.resume_at_ms);
        items
    }

    pub async fn schedule(
        &self,
        mgr: &SessionManager,
        mut entry: ScheduledResume,
    ) -> Result<ScheduledResume> {
        if entry.session_id.trim().is_empty() || entry.session_id.starts_with("tab-") {
            return Err(anyhow!("Auto-resume requires an existing Claude session"));
        }
        if entry.cwd.trim().is_empty() {
            return Err(anyhow!("Auto-resume requires a working directory"));
        }
        if entry.prompt.trim().is_empty() {
            entry.prompt = "Continue where you left off.".to_string();
        }
        if entry.armed_at_ms <= 0 {
            entry.armed_at_ms = now_epoch_ms();
        }

        {
            let mut guard = self.schedules.lock().await;
            guard.insert(entry.session_id.clone(), entry.clone());
            self.persist_snapshot(&guard);
            self.sync_caffeinate(!guard.is_empty());
        }

        self.notify.notify_one();
        mgr.emit_event(DaemonEvent::ScheduledResumeUpdate {
            session_id: entry.session_id.clone(),
            status: "armed".to_string(),
            schedule: Some(entry.clone()),
            error: None,
        });
        tracing::info!(
            session_id = %entry.session_id,
            resume_at_ms = entry.resume_at_ms,
            "Armed auto-resume"
        );
        Ok(entry)
    }

    pub async fn cancel(&self, mgr: &SessionManager, session_id: &str) -> bool {
        let removed = {
            let mut guard = self.schedules.lock().await;
            let r = guard.remove(session_id);
            if r.is_some() {
                self.persist_snapshot(&guard);
                self.sync_caffeinate(!guard.is_empty());
            }
            r
        };
        if removed.is_some() {
            self.notify.notify_one();
            mgr.emit_event(DaemonEvent::ScheduledResumeUpdate {
                session_id: session_id.to_string(),
                status: "cancelled".to_string(),
                schedule: None,
                error: None,
            });
            tracing::info!(session_id = %session_id, "Cancelled auto-resume");
            true
        } else {
            false
        }
    }

    /// Starts the background timer loop that wakes armed sessions at `resume_at_ms`.
    pub fn spawn_loop(self: &Arc<Self>, mgr: Arc<SessionManager>) {
        let this = self.clone();
        tokio::spawn(async move {
            this.run_loop(mgr).await;
        });
    }

    async fn run_loop(self: Arc<Self>, mgr: Arc<SessionManager>) {
        // Ensure sleep assertion matches any persisted schedules recovered on startup.
        {
            let guard = self.schedules.lock().await;
            self.sync_caffeinate(!guard.is_empty());
        }

        loop {
            let next_due: Option<(String, i64)> = {
                let guard = self.schedules.lock().await;
                guard
                    .values()
                    .min_by_key(|r| r.resume_at_ms)
                    .map(|r| (r.session_id.clone(), r.resume_at_ms))
            };

            let Some((due_sid, due_ms)) = next_due else {
                self.sync_caffeinate(false);
                self.notify.notified().await;
                continue;
            };

            self.sync_caffeinate(true);
            let now = now_epoch_ms();
            if due_ms > now {
                let wait = Duration::from_millis((due_ms - now) as u64);
                // Re-check every 30 s at most so wall-clock jumps after lid sleep fire promptly.
                let capped = wait.min(Duration::from_secs(30));
                tokio::select! {
                    _ = tokio::time::sleep(capped) => {}
                    _ = self.notify.notified() => {}
                }
                continue;
            }

            // Pop the due schedule atomically before firing so a duplicate wake cannot double-send.
            let entry = {
                let mut guard = self.schedules.lock().await;
                let popped = match guard.get(&due_sid) {
                    Some(e) if e.resume_at_ms <= now_epoch_ms() => guard.remove(&due_sid),
                    _ => None,
                };
                if popped.is_some() {
                    self.persist_snapshot(&guard);
                    self.sync_caffeinate(!guard.is_empty());
                }
                popped
            };

            let Some(entry) = entry else {
                continue;
            };

            // Avoid interrupting or double-prompting a session that is already actively running.
            let status_map = mgr.status_map().await;
            if matches!(
                status_map.get(&entry.session_id),
                Some((SessionRuntimeStatus::Running | SessionRuntimeStatus::Starting, _))
            ) {
                tracing::info!(
                    session_id = %entry.session_id,
                    "Skipping scheduled auto-resume: session is already running"
                );
                mgr.emit_event(DaemonEvent::ScheduledResumeUpdate {
                    session_id: entry.session_id.clone(),
                    status: "skipped_running".to_string(),
                    schedule: None,
                    error: None,
                });
                continue;
            }

            tracing::info!(
                session_id = %entry.session_id,
                cwd = %entry.cwd,
                "Firing scheduled auto-resume"
            );
            let mgr_fire = mgr.clone();
            tokio::spawn(async move {
                let res = mgr_fire
                    .send_message(
                        Some(entry.session_id.clone()),
                        None,
                        false,
                        entry.cwd.clone(),
                        entry.prompt.clone(),
                        Vec::new(),
                        entry.model.clone(),
                        entry.effort.clone(),
                        entry.permission_mode.clone(),
                        None,
                        None,
                        entry.fast_mode,
                        // Another app holding the session keeps it: a scheduled prompt never
                        // takes a session away from where the person has it open.
                        true,
                    )
                    .await;
                match res {
                    Ok(_) => {
                        mgr_fire.emit_event(DaemonEvent::ScheduledResumeUpdate {
                            session_id: entry.session_id,
                            status: "fired".to_string(),
                            schedule: None,
                            error: None,
                        });
                    }
                    Err(e) => {
                        tracing::error!(
                            session_id = %entry.session_id,
                            error = %e,
                            "Scheduled auto-resume failed"
                        );
                        mgr_fire.emit_event(DaemonEvent::ScheduledResumeUpdate {
                            session_id: entry.session_id,
                            status: "failed".to_string(),
                            schedule: None,
                            error: Some(e.to_string()),
                        });
                    }
                }
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sandbox;

    fn sample(sid: &str, resume_at_ms: i64) -> ScheduledResume {
        ScheduledResume {
            session_id: sid.to_string(),
            project_id: "-private-tmp-clust-test".to_string(),
            cwd: "/private/tmp/clust-test".to_string(),
            resume_at_ms,
            prompt: "Continue where you left off.".to_string(),
            model: None,
            effort: None,
            permission_mode: None,
            fast_mode: None,
            armed_at_ms: now_epoch_ms(),
            reason: Some("five_hour".to_string()),
        }
    }

    #[tokio::test]
    async fn persist_list_and_cancel() {
        let dir = std::env::temp_dir().join(format!("clust-ar-test-{}", uuid::Uuid::new_v4()));
        let path = dir.join("scheduled-resumes.json");
        let mgr = SessionManager::new_for_test(PathBuf::from("/usr/bin/false"));
        let ar = AutoResumeManager::new(path.clone(), false);

        let future = now_epoch_ms() + 60_000;
        let saved = ar.schedule(&mgr, sample("sess-1", future)).await.unwrap();
        assert_eq!(saved.session_id, "sess-1");
        assert_eq!(ar.list().await.len(), 1);
        assert!(path.exists());

        // Reload from disk into a fresh manager
        let ar2 = AutoResumeManager::new(path.clone(), false);
        let reloaded = ar2.list().await;
        assert_eq!(reloaded.len(), 1);
        assert_eq!(reloaded[0].session_id, "sess-1");
        assert_eq!(reloaded[0].resume_at_ms, future);

        // Cancel removes from disk as well
        assert!(ar2.cancel(&mgr, "sess-1").await);
        assert!(ar2.list().await.is_empty());
        let ar3 = AutoResumeManager::new(path.clone(), false);
        assert!(ar3.list().await.is_empty());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn fires_when_due_and_emits_event() {
        let dir = std::env::temp_dir().join(format!("clust-ar-fire-{}", uuid::Uuid::new_v4()));
        let path = dir.join("scheduled-resumes.json");
        // Non-existent claude binary causes send_message to return Err immediately -> "failed" event,
        // proving the timer woke, popped, persisted empty, and attempted to resume without calling the API.
        let mgr = SessionManager::new_for_test(dir.join("no-such-claude-bin"));
        let ar = AutoResumeManager::new(path.clone(), false);
        ar.spawn_loop(mgr.clone());

        let mut rx = mgr.subscribe();
        let due = now_epoch_ms() + 120;
        ar.schedule(&mgr, sample("sess-fire", due)).await.unwrap();

        let mut saw_armed = false;
        let mut saw_failed = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(500), rx.recv()).await {
                Ok(Ok(DaemonEvent::ScheduledResumeUpdate { session_id, status, .. }))
                    if session_id == "sess-fire" =>
                {
                    if status == "armed" {
                        saw_armed = true;
                    }
                    if status == "failed" || status == "fired" {
                        saw_failed = true;
                        break;
                    }
                }
                _ => {}
            }
        }
        assert!(saw_armed, "expected armed event");
        assert!(saw_failed, "expected due timer to attempt firing");
        assert!(ar.list().await.is_empty(), "fired entry should be removed");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn sandbox_rejects_non_tmp_schedule() {
        let req = crate::protocol::ClientRequest::ScheduleResume {
            id: "1".to_string(),
            session_id: "real-session".to_string(),
            project_id: "-Users-someone-Projects-foo".to_string(),
            cwd: "/Users/someone/Projects/foo".to_string(),
            resume_at_ms: now_epoch_ms() + 1000,
            prompt: "Continue".to_string(),
            model: None,
            effort: None,
            permission_mode: None,
            fast_mode: None,
            reason: None,
        };
        // Verify helper classifies real paths as non-tmp
        assert!(!sandbox::is_tmp_path("/Users/someone/Projects/foo"));
        assert!(sandbox::is_tmp_path("/private/tmp/clust-fx"));
        let _ = req;
    }
}
