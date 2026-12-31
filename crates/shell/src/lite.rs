//! Keep the upstream settings format, but enforce the Lite subset after every load and edit.
use smooth_core::config::{Ai, Config, Island, Tile};

pub fn island(i: Island) -> bool {
    !matches!(i, Island::Ai | Island::Github | Island::ScreenTime)
}

pub fn tile(t: Tile) -> bool {
    !matches!(t, Tile::Focus | Tile::ColourPicker)
}

pub fn apply(c: &mut Config) {
    c.general.updates = false;
    c.home.timer = false;
    c.home.todo = false;
    c.pill.lyrics = false;
    c.weather.air = false;
    c.feeds.github.clear();
    c.feeds.calendars.clear();
    c.ai = Ai { t3: false, claude: false, codex: false, ask_claude: false, ask_codex: false, orca: false, warn: false, ..Ai::default() };
    for row in [&mut c.bar.left, &mut c.bar.order, &mut c.bar.right] {
        row.retain(|i| island(*i));
    }
    c.quick.tiles.retain(|t| tile(*t));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lite_keeps_local_calendar_and_music_and_filters_imports() {
        let mut c = Config::default();
        c.bar.left.push(Island::Github);
        c.bar.order.push(Island::ScreenTime);
        c.bar.right.push(Island::Ai);
        c.feeds.github = "sample".into();
        c.feeds.calendars.push("example.ics".into());
        c.ai.sources.push("example.json".into());
        c.ai.ask_codex = true;
        c.weather.air = true;
        c.pill.lyrics = true;
        c.home.calendar = true;
        c.home.media = true;
        c.repair();
        apply(&mut c);
        assert!(c.home.calendar && c.home.media);
        assert!(!c.general.updates && !c.home.timer && !c.home.todo && !c.weather.air && !c.pill.lyrics);
        assert!(c.feeds.github.is_empty() && c.feeds.calendars.is_empty() && c.ai.sources.is_empty());
        assert!(!c.ai.ask_codex && !c.ai.claude && !c.ai.codex && !c.ai.t3);
        assert!(c.quick.tiles.iter().all(|t| tile(*t)));
        for i in [Island::Github, Island::ScreenTime, Island::Ai] {
            assert!(c.bar.zone(i).is_none());
        }
        let mut again = Config::parse(&c.text().unwrap());
        apply(&mut again);
        assert_eq!(c, again);
    }
}
