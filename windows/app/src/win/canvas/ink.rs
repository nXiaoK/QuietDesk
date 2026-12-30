//! Legacy Windows hosts echo accepted annotations. Mac and Linux send only the host's
//! own layer, so a viewer keeps its pen separate from received points.
use super::{Mark, SurfaceAction};
const LIMIT: usize = 4096;
#[derive(Default)]
pub(super) struct Layers {
    separate: bool,
    pub local: Vec<Mark>,
    pub peer: Vec<Mark>,
}
impl Layers {
    pub fn begin(&mut self, host: Option<&str>) {
        self.clear();
        self.separate = matches!(host, Some("macos" | "linux"));
    }
    pub fn independent(&mut self) {
        self.separate = true;
    }
    pub fn clear(&mut self) {
        self.local.clear();
        self.peer.clear();
    }
    pub fn outgoing(&mut self, kind: SurfaceAction, points: &[Mark]) -> bool {
        if self.separate {
            if kind == SurfaceAction::Clear {
                self.local.clear();
            } else if points.len() <= LIMIT - self.local.len() {
                self.local.extend_from_slice(points)
            } else {
                return false;
            }
        }
        true
    }
    pub fn receive(&mut self, points: Option<Vec<Mark>>) {
        match points {
            Some(values) if values.len() <= LIMIT - self.peer.len() => self.peer.extend(values),
            None => self.peer.clear(),
            _ => {}
        }
    }
    pub fn can_clear(&self) -> bool {
        if self.separate { !self.local.is_empty() } else { !self.peer.is_empty() }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn clear_is_scoped_to_the_correct_surface_for_echo_and_independent_hosts() {
        let mut ink = Layers::default();
        let dot = Mark { id: 0, x: 1300, y: 2700, pressure: None, tilt_x: None, tilt_y: None };
        ink.begin(Some("macos"));
        assert!(ink.outgoing(SurfaceAction::Points, std::slice::from_ref(&dot)));
        ink.receive(Some(vec![dot.clone()]));
        assert!(ink.can_clear());
        ink.outgoing(SurfaceAction::Clear, &[]);
        assert!(!ink.can_clear() && ink.peer.len() == 1);
        ink.outgoing(SurfaceAction::Points, &vec![dot.clone(); LIMIT]);
        ink.receive(None);
        assert_eq!(ink.local.len(), LIMIT);
        assert!(!ink.outgoing(SurfaceAction::Points, std::slice::from_ref(&dot)));
        ink.begin(Some("windows"));
        assert!(ink.peer.is_empty() && ink.local.is_empty());
        ink.outgoing(SurfaceAction::Points, std::slice::from_ref(&dot));
        assert!(ink.local.is_empty());
        ink.receive(Some(vec![dot.clone()]));
        assert!(ink.can_clear());
        ink.receive(None);
        assert!(!ink.can_clear());
        ink.independent();
        assert!(ink.outgoing(SurfaceAction::Points, std::slice::from_ref(&dot)));
        ink.receive(None);
        assert!(ink.can_clear());
    }
}
