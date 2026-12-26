//! The chooser process owns one window. The bridge owns session state.
use super::{Request, Result, log};
use dbus::arg::{PropMap, prop_cast};
use std::{
    env,
    ffi::OsStr,
    fs,
    path::PathBuf,
    process::{Command, Output, Stdio},
    thread,
    time::Duration,
};

pub(super) enum Choice {
    Guest,
    Host,
    Cancel,
}

impl Request {
    pub(super) fn ask(&self) -> Result<Choice> {
        let Some(program) = env::var_os("NOOK_ASK_CHOOSER") else {
            return Ok(Choice::Guest);
        };
        let (_, _, options) = self.call.read3::<String, String, PropMap>()?;
        let multiple = prop_cast::<bool>(&options, "multiple") == Some(&true);
        let operation = match self.call.member().as_deref() {
            Some("SaveFiles") => "save-files",
            Some("SaveFile") => "save",
            _ if prop_cast::<bool>(&options, "directory") == Some(&true) => {
                if multiple {
                    "directories"
                } else {
                    "directory"
                }
            }
            _ if multiple => "files",
            _ => "open",
        };
        self.dialog(&program, operation, "nook-chooser-host", None)
    }

    /// Ask for one operation. `marker` remembers the choice, and a link comes
    /// with the guest application that can open it, if there is one.
    pub(super) fn dialog(
        &self,
        program: &OsStr,
        operation: &str,
        marker: &str,
        link: Option<(&str, Option<&str>)>,
    ) -> Result<Choice> {
        let guest = !matches!(link, Some((_, None)));
        // The guest runtime directory survives a bridge restart, but is
        // private to one instance and disappears with its user session.
        let marker = PathBuf::from(env::var("XDG_RUNTIME_DIR")?).join(marker);
        let initial = if marker.is_file() || !guest {
            "host"
        } else {
            "guest"
        };
        let mut dialog = Command::new(program);
        dialog
            .arg(env::var("NOOK_SANDBOX")?)
            .args([operation, initial]);
        if let Some((link, application)) = link {
            dialog.args([link, application.unwrap_or_default()]);
        }
        let Some(output) = self.output(dialog.stdout(Stdio::piped()))? else {
            return Ok(Choice::Cancel);
        };
        if !output.status.success() {
            return Err(format!("chooser exited with {}", output.status).into());
        }
        let host = match output.stdout.as_slice() {
            b"host\n" => true,
            b"guest\n" => false,
            b"cancel\n" => return Ok(Choice::Cancel),
            _ => return Err("invalid chooser response".into()),
        };
        // Without a guest application Host was the only place to choose.
        if !guest {
            return Ok(Choice::Host);
        }
        let update = if host {
            fs::File::create_new(marker).map(drop)
        } else {
            fs::remove_file(marker)
        };
        if let Err(error) = update
            && !matches!(
                (host, error.kind()),
                (true, std::io::ErrorKind::AlreadyExists) | (false, std::io::ErrorKind::NotFound)
            )
        {
            log(format!("could not remember chooser focus: {error}"));
        }
        Ok(if host { Choice::Host } else { Choice::Guest })
    }

    /// Wait for a helper, or stop it and return None if the request is closed.
    pub(super) fn output(&self, command: &mut Command) -> Result<Option<Output>> {
        let mut child = command.spawn()?;
        while child.try_wait()?.is_none() {
            if self.cancelled() {
                let _ = child.kill();
                child.wait()?;
                return Ok(None);
            }
            thread::sleep(Duration::from_millis(25));
        }
        Ok(Some(child.wait_with_output()?))
    }
}
