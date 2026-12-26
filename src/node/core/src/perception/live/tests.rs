//! 实时上下文的行为，按出口分开。

mod background;
mod focus;
mod privacy;
mod recent;
mod screen;
mod text;

use super::LiveContextError;

fn blocked<T>(reason: &str) -> Result<T, LiveContextError> {
    Err(LiveContextError::Blocked(reason.into()))
}

fn unavailable<T>(reason: &str) -> Result<T, LiveContextError> {
    Err(LiveContextError::Unavailable(reason.into()))
}
