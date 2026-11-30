use std::env;
use std::fs::{self, OpenOptions};
use std::io::{self, IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};

use crossterm::event::{
    self, DisableMouseCapture, EnableMouseCapture, Event, KeyCode, KeyEvent, KeyEventKind,
    KeyModifiers, MouseButton, MouseEvent, MouseEventKind,
};
use crossterm::execute;
use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Position, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::Span;
use ratatui::widgets::{Block, List, ListItem, ListState, Paragraph, Wrap};

const RESOLVER: &str = include_str!("../../config.awk");
const PRESETS: [(&str, &str); 3] = [
    ("Default", ""),
    ("QEMU VirtIO", "E1000=n\n"),
    (
        "Full image",
        "BUILD_ISO=y\nAPP_HELLO=y\nAPP_HEXDUMP=y\nAPP_MANDELBROT=y\n",
    ),
];

struct Setting {
    key: String,
    category: String,
    label: String,
    default: bool,
    requested: bool,
    effective: bool,
    description: String,
    unavailable: String,
}

fn resolve(input: &str) -> io::Result<Vec<Setting>> {
    let mut child = Command::new("awk")
        .env("LC_ALL", "C")
        .args(["-v", "format=menu", RESOLVER])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let write_result = child.stdin.take().unwrap().write_all(input.as_bytes());
    let output = child.wait_with_output()?;
    if !output.status.success() {
        return Err(io::Error::other(
            String::from_utf8_lossy(&output.stderr).trim().to_owned(),
        ));
    }
    write_result?;
    String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(|line| {
            let fields: Vec<_> = line.split('|').collect();
            let [
                key,
                category,
                label,
                default,
                requested,
                effective,
                description,
                unavailable,
            ] = fields.as_slice()
            else {
                return Err(io::Error::other("Invalid option metadata from resolver"));
            };
            Ok(Setting {
                key: (*key).into(),
                category: (*category).into(),
                label: (*label).into(),
                default: *default == "y",
                requested: *requested == "y",
                effective: *effective == "y",
                description: (*description).into(),
                unavailable: (*unavailable).into(),
            })
        })
        .collect()
}

fn config_text(settings: &[Setting]) -> String {
    settings
        .iter()
        .map(|setting| {
            format!(
                "{}={}\n",
                setting.key,
                if setting.requested { "y" } else { "n" }
            )
        })
        .collect()
}

fn load(path: &Path, optional: bool) -> io::Result<String> {
    match fs::read_to_string(path) {
        Err(error) if optional && error.kind() == io::ErrorKind::NotFound => Ok(String::new()),
        result => result,
    }
}

fn save(path: &Path, text: &str) -> io::Result<()> {
    let mut temporary_name = path.as_os_str().to_owned();
    temporary_name.push(format!(".{}.tmp", std::process::id()));
    let temporary = PathBuf::from(temporary_name);
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temporary)?;
    let result = (|| {
        file.write_all(text.as_bytes())?;
        file.sync_all()?;
        fs::rename(&temporary, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(temporary);
    }
    result
}

#[derive(Clone, Copy, PartialEq)]
enum Screen {
    Settings,
    Search,
    Presets,
    Review,
    Discard,
}

#[derive(Clone, Copy)]
enum Click {
    Category(usize),
    Setting(usize),
    Preset(usize),
    Key(KeyCode),
}

type ClickTargets = Vec<(Rect, Click)>;

struct App {
    path: PathBuf,
    original: String,
    settings: Vec<Setting>,
    categories: Vec<String>,
    category: usize,
    category_focus: bool,
    list: ListState,
    query: String,
    preset: usize,
    screen: Screen,
    error: String,
    saved: bool,
}

impl App {
    fn new(path: PathBuf, input: &str) -> io::Result<Self> {
        let settings = resolve(input)?;
        let mut categories: Vec<String> = Vec::new();
        for setting in &settings {
            if !categories.contains(&setting.category) {
                categories.push(setting.category.clone());
            }
        }
        Ok(Self {
            path,
            original: config_text(&settings),
            settings,
            categories,
            category: 0,
            category_focus: false,
            list: ListState::default().with_selected(Some(0)),
            query: String::new(),
            preset: 0,
            screen: Screen::Settings,
            error: String::new(),
            saved: false,
        })
    }

    fn visible(&self) -> Vec<usize> {
        let query = self.query.to_lowercase();
        self.settings
            .iter()
            .enumerate()
            .filter(|(_, setting)| {
                if query.is_empty() {
                    return setting.category == self.categories[self.category];
                }
                [
                    &setting.key,
                    &setting.label,
                    &setting.category,
                    &setting.description,
                ]
                .iter()
                .any(|text| text.to_lowercase().contains(&query))
            })
            .map(|(index, _)| index)
            .collect()
    }

    fn reset_selection(&mut self) {
        self.list = ListState::default().with_selected((!self.visible().is_empty()).then_some(0));
    }

    fn set_config(&mut self, input: &str) -> bool {
        match resolve(input) {
            Ok(settings) => {
                self.settings = settings;
                true
            }
            Err(error) => {
                self.error = error.to_string();
                false
            }
        }
    }

    fn toggle(&mut self) {
        let visible = self.visible();
        let Some(&index) = self.list.selected().and_then(|row| visible.get(row)) else {
            return;
        };
        let setting = &mut self.settings[index];
        if !setting.unavailable.is_empty() {
            return;
        }
        let previous = setting.requested;
        setting.requested = !previous;
        if !self.set_config(&config_text(&self.settings)) {
            self.settings[index].requested = previous;
        }
    }

    fn quit(&mut self) -> bool {
        let dirty = config_text(&self.settings) != self.original;
        if dirty {
            self.screen = Screen::Discard;
        }
        !dirty
    }

    fn mouse(&mut self, event: MouseEvent, targets: &ClickTargets) -> bool {
        if event.kind != MouseEventKind::Down(MouseButton::Left) {
            return false;
        }
        let position = Position::new(event.column, event.row);
        let Some((_, click)) = targets.iter().find(|(area, _)| area.contains(position)) else {
            return false;
        };
        self.error.clear();
        match *click {
            Click::Category(category) => {
                self.screen = Screen::Settings;
                self.category_focus = true;
                self.category = category;
                self.query.clear();
                self.reset_selection();
            }
            Click::Setting(row) => {
                self.screen = Screen::Settings;
                self.category_focus = false;
                self.list.select(Some(row));
                self.toggle();
            }
            Click::Preset(preset) => {
                self.preset = preset;
                return self.key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
            }
            Click::Key(code) => return self.key(KeyEvent::new(code, KeyModifiers::NONE)),
        }
        false
    }

    fn key(&mut self, key: KeyEvent) -> bool {
        let quit = key.code == KeyCode::Char('c') && key.modifiers.contains(KeyModifiers::CONTROL);
        self.error.clear();
        if quit {
            return self.quit();
        }
        match self.screen {
            Screen::Search => match key.code {
                KeyCode::Esc => {
                    self.query.clear();
                    self.reset_selection();
                    self.screen = Screen::Settings;
                }
                KeyCode::Enter => self.screen = Screen::Settings,
                KeyCode::Backspace => {
                    self.query.pop();
                    self.reset_selection();
                }
                KeyCode::Char(character) => {
                    self.query.push(character);
                    self.reset_selection();
                }
                _ => {}
            },
            Screen::Settings => match key.code {
                KeyCode::Up | KeyCode::Down if self.category_focus => {
                    self.category = move_index(self.category, self.categories.len(), key.code);
                    self.query.clear();
                    self.reset_selection();
                }
                KeyCode::Up | KeyCode::Down => {
                    let count = self.visible().len();
                    if count != 0 {
                        self.list.select(Some(move_index(
                            self.list.selected().unwrap_or(0),
                            count,
                            key.code,
                        )));
                    }
                }
                KeyCode::Left => self.category_focus = true,
                KeyCode::Right => self.category_focus = false,
                KeyCode::Tab | KeyCode::BackTab => {
                    self.category_focus = !self.category_focus;
                }
                KeyCode::Char('/') => {
                    self.category_focus = false;
                    self.screen = Screen::Search;
                }
                KeyCode::Char(' ') if !self.category_focus => self.toggle(),
                KeyCode::F(2) => self.screen = Screen::Review,
                KeyCode::F(3) => self.screen = Screen::Presets,
                KeyCode::F(4) => {
                    self.set_config("");
                }
                KeyCode::Char('q') => return self.quit(),
                KeyCode::Esc if !self.query.is_empty() => {
                    self.query.clear();
                    self.reset_selection();
                }
                KeyCode::Esc => return self.quit(),
                _ => {}
            },
            Screen::Presets => match key.code {
                KeyCode::Up | KeyCode::Down => {
                    self.preset = move_index(self.preset, PRESETS.len(), key.code)
                }
                KeyCode::Enter => {
                    self.set_config(PRESETS[self.preset].1);
                    self.screen = Screen::Settings;
                }
                KeyCode::Esc => self.screen = Screen::Settings,
                _ => {}
            },
            Screen::Review => match key.code {
                KeyCode::Enter => match save(&self.path, &config_text(&self.settings)) {
                    Ok(()) => {
                        self.saved = true;
                        return true;
                    }
                    Err(error) => {
                        self.error = format!("Could not save {}: {error}", self.path.display())
                    }
                },
                KeyCode::Esc => self.screen = Screen::Settings,
                _ => {}
            },
            Screen::Discard => match key.code {
                KeyCode::Char('d') => return true,
                KeyCode::Esc => self.screen = Screen::Settings,
                _ => {}
            },
        }
        false
    }
}

fn move_index(index: usize, count: usize, key: KeyCode) -> usize {
    if key == KeyCode::Up {
        index.saturating_sub(1)
    } else {
        (index + 1).min(count - 1)
    }
}

fn flag(value: bool) -> &'static str {
    if value { "On" } else { "Off" }
}

fn panel(title: &str) -> Block<'_> {
    Block::bordered()
        .title(title)
        .title_style(Style::default().fg(Color::Cyan).bold())
}

fn highlight() -> Style {
    Style::default().add_modifier(Modifier::REVERSED | Modifier::BOLD)
}

fn click_rows(
    targets: &mut ClickTargets,
    area: Rect,
    offset: usize,
    count: usize,
    action: impl Fn(usize) -> Click,
) {
    for (row, index) in (offset..count).take(area.height.into()).enumerate() {
        targets.push((
            Rect::new(area.x, area.y + row as u16, area.width, 1),
            action(index),
        ));
    }
}

fn render_settings(frame: &mut Frame, area: Rect, app: &mut App, targets: &mut ClickTargets) {
    let (category_area, list_area, help_area) = if area.width >= 105 {
        let [categories, settings, help] = Layout::horizontal([
            Constraint::Length(22),
            Constraint::Min(35),
            Constraint::Percentage(32),
        ])
        .areas(area);
        (categories, settings, help)
    } else {
        let [categories, settings, help] = Layout::vertical([
            Constraint::Length(3),
            Constraint::Min(5),
            Constraint::Length(6),
        ])
        .areas(area);
        (categories, settings, help)
    };
    if area.width >= 105 {
        let style = if app.category_focus {
            highlight()
        } else {
            Style::default().bold()
        };
        let mut category_state = ListState::default().with_selected(Some(app.category));
        let categories = List::new(app.categories.iter().map(String::as_str))
            .block(panel("Categories"))
            .highlight_style(style)
            .highlight_symbol("> ");
        frame.render_stateful_widget(categories, category_area, &mut category_state);
        click_rows(
            targets,
            panel("").inner(category_area),
            category_state.offset(),
            app.categories.len(),
            Click::Category,
        );
    } else {
        let title = if app.category_focus {
            "Categories · focused"
        } else {
            "Categories"
        };
        let block = panel(title);
        let inner = block.inner(category_area);
        frame.render_widget(block, category_area);
        let mut x = inner.x;
        for (index, category) in app.categories.iter().enumerate() {
            let label = Span::raw(if index == app.category {
                format!("[{category}]")
            } else {
                category.clone()
            });
            let width = (label.width() as u16).min(inner.right().saturating_sub(x));
            if width == 0 {
                break;
            }
            let tab = Rect::new(x, inner.y, width, 1);
            frame.render_widget(Paragraph::new(label), tab);
            targets.push((tab, Click::Category(index)));
            x += width + 3;
        }
    }

    let visible = app.visible();
    let items = visible.iter().map(|&index| {
        let setting = &app.settings[index];
        let value = if setting.unavailable.is_empty() {
            flag(setting.effective)
        } else {
            "Unavailable"
        };
        ListItem::new(format!("{value:11} {}", setting.label))
    });
    let title = if app.query.is_empty() {
        "Settings"
    } else {
        "Search results"
    };
    if visible.is_empty() {
        frame.render_widget(
            Paragraph::new("No settings match your search.").block(panel(title)),
            list_area,
        );
    } else {
        let style = if app.category_focus {
            Style::default().bold()
        } else {
            highlight()
        };
        frame.render_stateful_widget(
            List::new(items)
                .block(panel(title))
                .highlight_style(style)
                .highlight_symbol("> "),
            list_area,
            &mut app.list,
        );
        click_rows(
            targets,
            panel("").inner(list_area),
            app.list.offset(),
            visible.len(),
            Click::Setting,
        );
    }
    let help = app
        .list
        .selected()
        .and_then(|row| visible.get(row))
        .map(|&index| {
            let setting = &app.settings[index];
            if setting.unavailable.is_empty() {
                format!(
                    "{}\nDefault: {}",
                    setting.description,
                    flag(setting.default)
                )
            } else {
                format!("{}\n{}", setting.unavailable, setting.description)
            }
        })
        .unwrap_or_default();
    frame.render_widget(
        Paragraph::new(help)
            .wrap(Wrap { trim: true })
            .block(panel("Details")),
        help_area,
    );
}

fn render(frame: &mut Frame, app: &mut App, targets: &mut ClickTargets) {
    targets.clear();
    let area = frame.area();
    if area.width < 58 || area.height < 17 {
        let message = if app.screen == Screen::Discard {
            "Unsaved changes. D Discard · Esc Back"
        } else {
            "Resize to at least 58×17. Esc to exit."
        };
        frame.render_widget(Paragraph::new(message).wrap(Wrap { trim: true }), area);
        return;
    }
    let [header, body, footer] = Layout::vertical([
        Constraint::Length(2),
        Constraint::Min(1),
        Constraint::Length(2),
    ])
    .areas(area);
    let dirty = if config_text(&app.settings) == app.original {
        ""
    } else {
        "  ·  Unsaved changes"
    };
    frame.render_widget(
        Paragraph::new(format!(
            "Bare Metal OS  /  Build configuration{dirty}\n{}",
            app.path.display()
        ))
        .style(Style::default().bold()),
        header,
    );
    let (hint, actions): (String, &[(&str, KeyCode)]) = match app.screen {
        Screen::Settings => {
            render_settings(frame, body, app, targets);
            (
                "↑↓ Move   ←→ Switch pane   Space or click to toggle".into(),
                &[
                    ("F2 Review", KeyCode::F(2)),
                    ("F3 Presets", KeyCode::F(3)),
                    ("F4 Reset", KeyCode::F(4)),
                    ("/ Find", KeyCode::Char('/')),
                    ("Esc Back/Quit", KeyCode::Esc),
                ],
            )
        }
        Screen::Search => {
            render_settings(frame, body, app, targets);
            (
                format!("Search: {}", app.query),
                &[
                    ("Enter Keep filter", KeyCode::Enter),
                    ("Esc Clear", KeyCode::Esc),
                ],
            )
        }
        Screen::Presets => {
            let mut state = ListState::default().with_selected(Some(app.preset));
            let list = List::new(PRESETS.iter().map(|(label, _)| *label))
                .block(panel("Presets"))
                .highlight_style(highlight())
                .highlight_symbol("> ");
            frame.render_stateful_widget(list, body, &mut state);
            click_rows(
                targets,
                panel("").inner(body),
                state.offset(),
                PRESETS.len(),
                Click::Preset,
            );
            (
                "↑↓ Move or click a preset".into(),
                &[("Enter Apply", KeyCode::Enter), ("Esc Back", KeyCode::Esc)],
            )
        }
        Screen::Review => {
            let enabled = |key: &str| {
                app.settings
                    .iter()
                    .any(|setting| setting.key == key && setting.effective)
            };
            let names: Vec<_> = [
                ("APP_HELLO", "hello"),
                ("APP_HEXDUMP", "hexdump"),
                ("APP_MANDELBROT", "mandelbrot"),
            ]
            .into_iter()
            .filter_map(|(key, name)| enabled(key).then_some(name))
            .collect();
            let artifacts = if enabled("BUILD_ISO") {
                "ELF + ISO"
            } else {
                "ELF"
            };
            let mut summary = format!(
                "make produces: {artifacts}\nISO applications: {}\n\nChanges from defaults\n",
                if names.is_empty() {
                    "None".into()
                } else {
                    names.join(", ")
                }
            );
            let mut changed = false;
            for setting in &app.settings {
                if setting.requested != setting.default || setting.effective != setting.default {
                    changed = true;
                    let value = if setting.unavailable.is_empty() {
                        flag(setting.effective)
                    } else {
                        &setting.unavailable
                    };
                    summary.push_str(&format!("  {}: {value}\n", setting.label));
                }
            }
            if !changed {
                summary.push_str("  None");
            }
            frame.render_widget(
                Paragraph::new(summary)
                    .wrap(Wrap { trim: true })
                    .block(panel("Review & save")),
                body,
            );
            (
                String::new(),
                &[("Enter Save", KeyCode::Enter), ("Esc Back", KeyCode::Esc)],
            )
        }
        Screen::Discard => {
            frame.render_widget(
                Paragraph::new("Discard unsaved changes?").block(panel("Quit")),
                body,
            );
            (
                String::new(),
                &[
                    ("D Discard", KeyCode::Char('d')),
                    ("Esc Return to editing", KeyCode::Esc),
                ],
            )
        }
    };
    let message = if app.error.is_empty() {
        Paragraph::new(hint).wrap(Wrap { trim: true })
    } else {
        Paragraph::new(app.error.as_str()).style(Style::default().fg(Color::Red))
    };
    frame.render_widget(message, Rect::new(footer.x, footer.y, footer.width, 1));
    let mut x = footer.x;
    for &(label, code) in actions {
        let label = Span::styled(label, Style::default().fg(Color::Cyan));
        let width = label.width() as u16;
        if width > footer.right().saturating_sub(x) {
            break;
        }
        let area = Rect::new(x, footer.y + 1, width, 1);
        frame.render_widget(Paragraph::new(label), area);
        targets.push((area, Click::Key(code)));
        x += width + 3;
    }
}

struct MouseCapture;

impl Drop for MouseCapture {
    fn drop(&mut self) {
        let _ = execute!(io::stdout(), DisableMouseCapture);
    }
}

fn run() -> io::Result<()> {
    let mut args = env::args_os().skip(1);
    let path = PathBuf::from(
        args.next()
            .ok_or_else(|| io::Error::other("Missing configuration path"))?,
    );
    let mode = args.next();
    if !io::stdin().is_terminal() || !io::stdout().is_terminal() {
        return Err(io::Error::other(
            "menuconfig requires an interactive terminal; edit .config for headless builds",
        ));
    }
    let input = if mode.as_deref().is_some_and(|mode| mode == "defaults") {
        Ok(String::new())
    } else {
        load(
            &path,
            mode.as_deref().is_some_and(|mode| mode == "optional"),
        )
    }
    .map_err(|error| io::Error::other(format!("{}: {error}", path.display())))?;
    let mut app = App::new(path.clone(), &input)
        .map_err(|error| io::Error::other(format!("{}: {error}", path.display())))?;
    ratatui::run(|terminal| -> io::Result<()> {
        let _capture = MouseCapture;
        execute!(io::stdout(), EnableMouseCapture)?;
        let mut targets = ClickTargets::new();
        loop {
            terminal.draw(|frame| render(frame, &mut app, &mut targets))?;
            let done = match event::read()? {
                Event::Key(key) if key.kind == KeyEventKind::Press => app.key(key),
                Event::Mouse(mouse) => app.mouse(mouse, &targets),
                _ => false,
            };
            if done {
                return Ok(());
            }
        }
    })?;
    if app.saved {
        println!("Saved {}", app.path.display());
    }
    Ok(())
}

fn main() -> ExitCode {
    if let Err(error) = run() {
        eprintln!("menuconfig: {error}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

#[cfg(test)]
mod tests {
    use super::*;
    use ratatui::{Terminal, backend::TestBackend};

    #[test]
    fn clicks_follow_rendered_categories_and_setting_rows() {
        for (width, height, driver_tab, e1000_row) in
            [(80, 24, (17, 3), (5, 7)), (120, 32, (4, 4), (25, 4))]
        {
            let mut terminal = Terminal::new(TestBackend::new(width, height)).unwrap();
            let mut targets = ClickTargets::new();
            let mut app = App::new(".config".into(), "").unwrap();
            let event = |kind, (column, row)| MouseEvent {
                kind,
                column,
                row,
                modifiers: KeyModifiers::NONE,
            };
            let down = MouseEventKind::Down(MouseButton::Left);
            terminal
                .draw(|frame| render(frame, &mut app, &mut targets))
                .unwrap();
            app.mouse(event(down, driver_tab), &targets);
            assert_eq!(app.categories[app.category], "Drivers");

            terminal
                .draw(|frame| render(frame, &mut app, &mut targets))
                .unwrap();
            app.mouse(event(down, (0, 0)), &targets);
            assert_eq!(config_text(&app.settings), app.original);
            app.mouse(event(down, e1000_row), &targets);
            app.mouse(
                event(MouseEventKind::Up(MouseButton::Left), e1000_row),
                &targets,
            );
            assert!(config_text(&app.settings).contains("E1000=n\n"));
            assert!(config_text(&app.settings).contains("VIRTIO_NET=y\n"));
        }
    }

    fn screen(app: &mut App, width: u16, height: u16) -> String {
        let mut terminal = Terminal::new(TestBackend::new(width, height)).unwrap();
        terminal
            .draw(|frame| render(frame, app, &mut ClickTargets::new()))
            .unwrap();
        terminal.backend().to_string()
    }

    #[test]
    fn layouts_explain_disabled_dhcp_and_show_effective_review() {
        let mut app = App::new(".config".into(), "E1000=n\nVIRTIO_NET=n\nAPP_HELLO=y\n").unwrap();
        for (width, height) in [(80, 24), (120, 32)] {
            let display = screen(&mut app, width, height);
            assert!(display.contains("Unavailable"));
            assert!(display.contains("Requires a network driver"));
        }
        app.toggle();
        assert!(app.settings[0].requested);
        assert!(!app.settings[0].effective);
        app.screen = Screen::Review;
        let review = screen(&mut app, 80, 24);
        assert!(review.contains("ISO applications: hello"));
        assert!(review.contains("Start DHCP at boot: Requires a network driver"));
    }

    #[test]
    fn arrows_switch_panes_and_move_within_the_focused_pane() {
        let mut app = App::new(".config".into(), "").unwrap();
        let press = |code| KeyEvent::new(code, KeyModifiers::NONE);

        app.key(press(KeyCode::Left));
        app.key(press(KeyCode::Down));
        assert_eq!(app.categories[app.category], "Drivers");
        app.key(press(KeyCode::Char(' ')));
        assert_eq!(config_text(&app.settings), app.original);

        app.key(press(KeyCode::Right));
        app.key(press(KeyCode::Down));
        assert_eq!(app.categories[app.category], "Drivers");
        assert_eq!(app.list.selected(), Some(1));
        app.key(press(KeyCode::Char(' ')));
        assert!(config_text(&app.settings).contains("E1000=n\n"));
    }

    #[test]
    fn full_image_preset_enables_every_option_and_reviews_all_apps() {
        let mut app = App::new(".config".into(), "DHCP_BOOT=n\nE1000=n\n").unwrap();
        let press = |code| KeyEvent::new(code, KeyModifiers::NONE);

        app.key(press(KeyCode::F(3)));
        assert!(screen(&mut app, 80, 24).contains("Full image"));
        app.key(press(KeyCode::Down));
        app.key(press(KeyCode::Down));
        app.key(press(KeyCode::Enter));
        assert!(app.settings.iter().all(|setting| setting.effective));

        app.key(press(KeyCode::F(2)));
        let review = screen(&mut app, 80, 24);
        assert!(review.contains("make produces: ELF + ISO"));
        assert!(review.contains("ISO applications: hello, hexdump, mandelbrot"));
    }

    #[test]
    fn search_and_presets_only_edit_the_draft() {
        let mut app = App::new(".config".into(), "").unwrap();
        let press = |code| KeyEvent::new(code, KeyModifiers::NONE);
        app.key(press(KeyCode::Char('/')));
        for character in "e1000".chars() {
            app.key(press(KeyCode::Char(character)));
        }
        app.key(press(KeyCode::Enter));
        assert_eq!(app.visible().len(), 1);
        app.key(press(KeyCode::Char(' ')));
        assert!(config_text(&app.settings).contains("E1000=n\n"));
        assert!(app.screen == Screen::Settings);
        assert!(!app.key(press(KeyCode::Char('q'))));
        assert!(app.screen == Screen::Discard);
        app.key(press(KeyCode::Esc));
        app.key(press(KeyCode::F(4)));
        assert_eq!(config_text(&app.settings), app.original);
        app.key(press(KeyCode::F(3)));
        app.key(press(KeyCode::Down));
        app.key(press(KeyCode::Enter));
        assert!(config_text(&app.settings).contains("E1000=n\n"));
    }
}
