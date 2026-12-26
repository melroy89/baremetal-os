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
use ratatui::style::{Color, Modifier, Style, Stylize};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, List, ListItem, ListState, Paragraph, Wrap};

const RESOLVER: &str = include_str!("../../config.awk");
const PRESETS: [(&str, &str); 3] = [
    ("Default", ""),
    ("QEMU", "E1000=n\nATA=n\nNVME=n\nAHCI=n\nCPU_BOOST=n\n"),
    (
        "Full image",
        concat!(
            "VIRTIO_NET=y\nE1000=y\nRTL8168H=y\nI219=y\n",
            "RTL8139=y\nUSB_ECM=y\nUSB_HUB=y\n",
            "ATA=y\nVIRTIO_BLK=y\nNVME=y\nAHCI=y\n",
            "BUILD_ISO=y\nAPP_HELLO=y\nAPP_HEXDUMP=y\nAPP_MANDELBROT=y\nAPP_EDIT=y\n",
            "TINY_C=y\n",
        ),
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
    Reset,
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
    status: String,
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
            status: String::new(),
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

    fn save_draft(&mut self) -> bool {
        let text = config_text(&self.settings);
        match save(&self.path, &text) {
            Ok(()) => {
                self.original = text;
                self.status = format!("Saved {}", self.path.display());
                true
            }
            Err(error) => {
                self.error = format!("Could not save {}: {error}", self.path.display());
                false
            }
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
        self.status.clear();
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
        self.status.clear();
        if quit {
            return self.quit();
        }
        if key.code == KeyCode::F(10)
            && matches!(
                self.screen,
                Screen::Settings | Screen::Search | Screen::Review
            )
        {
            self.save_draft();
            return false;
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
                    if self
                        .settings
                        .iter()
                        .any(|setting| setting.requested != setting.default)
                    {
                        self.screen = Screen::Reset;
                    } else {
                        self.status = "Settings already match the defaults.".into();
                    }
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
                KeyCode::Enter => {
                    self.saved = self.save_draft();
                    return self.saved;
                }
                KeyCode::Esc => self.screen = Screen::Settings,
                _ => {}
            },
            Screen::Reset => match key.code {
                KeyCode::Enter => {
                    if self.set_config("") {
                        self.screen = Screen::Settings;
                        self.status = "Defaults restored.".into();
                    }
                }
                KeyCode::Esc => self.screen = Screen::Settings,
                _ => {}
            },
            Screen::Discard => match key.code {
                KeyCode::Enter | KeyCode::Char('d') => return true,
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

fn panel(title: &str, focused: bool) -> Block<'_> {
    Block::bordered()
        .title(title)
        .border_style(Style::default().fg(if focused {
            Color::Cyan
        } else {
            Color::DarkGray
        }))
        .title_style(Style::default().fg(Color::Reset).bold())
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
            Constraint::Length(24),
            Constraint::Min(35),
            Constraint::Percentage(34),
        ])
        .spacing(2)
        .areas(area);
        (categories, settings, help)
    } else {
        let [categories, settings, help] = Layout::vertical([
            Constraint::Length(3),
            Constraint::Fill(1),
            Constraint::Length(6),
        ])
        .areas(area);
        (categories, settings, help)
    };
    if area.width >= 105 {
        let block = panel("Categories", app.category_focus);
        let inner = block.inner(category_area);
        let mut category_state = ListState::default().with_selected(Some(app.category));
        let categories = List::new(app.categories.iter().map(String::as_str))
            .block(block)
            .highlight_style(if app.category_focus {
                highlight()
            } else {
                Style::default()
            })
            .highlight_symbol(if app.category_focus { "> " } else { "· " });
        frame.render_stateful_widget(categories, category_area, &mut category_state);
        click_rows(
            targets,
            inner,
            category_state.offset(),
            app.categories.len(),
            Click::Category,
        );
    } else {
        let block = panel("Categories", app.category_focus);
        let inner = block.inner(category_area);
        frame.render_widget(block, category_area);
        let mut x = inner.x;
        for (index, category) in app.categories.iter().enumerate() {
            let label = if index == app.category {
                Span::styled(
                    format!("[{category}]"),
                    if app.category_focus {
                        highlight()
                    } else {
                        Style::default()
                    },
                )
            } else {
                Span::raw(category.as_str())
            };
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
    let title = if app.query.is_empty() {
        "Settings"
    } else {
        "Search results"
    };
    let block = panel(title, !app.category_focus);
    let inner = block.inner(list_area);
    let items = visible.iter().map(|&index| {
        let setting = &app.settings[index];
        let label = Span::raw(setting.label.as_str());
        let (value, style) = if setting.unavailable.is_empty() {
            (flag(setting.effective), Style::default())
        } else {
            ("Unavailable", Style::default().add_modifier(Modifier::DIM))
        };
        let value = Span::styled(value, style);
        let padding = usize::from(inner.width)
            .saturating_sub(2 + label.width() + value.width())
            .max(1);
        ListItem::new(Line::from(vec![
            label,
            Span::raw(" ".repeat(padding)),
            value,
        ]))
    });
    if visible.is_empty() {
        frame.render_widget(
            Paragraph::new("No settings match your search.").block(block),
            list_area,
        );
    } else {
        frame.render_stateful_widget(
            List::new(items)
                .block(block)
                .highlight_style(if app.category_focus {
                    Style::default()
                } else {
                    highlight()
                })
                .highlight_symbol(if app.category_focus { "· " } else { "> " }),
            list_area,
            &mut app.list,
        );
        click_rows(
            targets,
            inner,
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
            let mut lines = vec![Line::from(setting.description.as_str())];
            if !setting.unavailable.is_empty() {
                lines.push(Line::from(Span::styled(
                    setting.unavailable.as_str(),
                    Style::default().bold(),
                )));
            }
            lines.push(Line::from(Span::styled(
                format!("Default: {}", flag(setting.default)),
                Style::default().add_modifier(Modifier::DIM),
            )));
            lines
        })
        .unwrap_or_default();
    frame.render_widget(
        Paragraph::new(help)
            .wrap(Wrap { trim: true })
            .block(panel("Details", false)),
        help_area,
    );
}

fn render(frame: &mut Frame, app: &mut App, targets: &mut ClickTargets) {
    targets.clear();
    let area = frame.area();
    if area.width < 58 || area.height < 17 {
        let message = match app.screen {
            Screen::Reset => "Restore defaults? Enter to confirm · Esc to cancel",
            Screen::Discard => "Discard unsaved changes and quit? Enter to confirm · Esc to cancel",
            _ => "Resize to at least 58×17. Esc to exit.",
        };
        frame.render_widget(Paragraph::new(message).wrap(Wrap { trim: true }), area);
        return;
    }
    let width = area.width.min(160);
    let x = area.x + (area.width - width) / 2;
    let header = Rect::new(x, area.y, width, 2);
    let spacing = u16::from(area.height >= 20);
    // Keep the footer anchored while changing screens, categories, or filters.
    let body_height = if width >= 105 {
        (area.height / 3 + 4).clamp(16, 23)
    } else {
        17
    };
    let body = Rect::new(
        x,
        header.bottom() + spacing,
        width,
        body_height.min(area.height - header.height - 2 - spacing * 2),
    );
    let footer = Rect::new(x, body.bottom() + spacing, width, 2);
    let dirty = if config_text(&app.settings) == app.original {
        ""
    } else {
        "  ·  Unsaved changes"
    };
    frame.render_widget(
        Paragraph::new(vec![
            Line::from(format!("Bare Metal OS  /  Build configuration{dirty}")).bold(),
            Line::from(app.path.display().to_string()).add_modifier(Modifier::DIM),
        ]),
        header,
    );
    let settings_actions = [
        ("Save", KeyCode::F(10)),
        ("Review", KeyCode::F(2)),
        ("Presets", KeyCode::F(3)),
        ("Reset", KeyCode::F(4)),
        ("Find", KeyCode::Char('/')),
        (
            if app.query.is_empty() {
                "Quit"
            } else {
                "Clear"
            },
            KeyCode::Esc,
        ),
    ];
    let (hint, actions): (String, &[(&str, KeyCode)]) = match app.screen {
        Screen::Settings => {
            render_settings(frame, body, app, targets);
            (
                "↑↓ Move   ←→ Switch pane   Space or click to toggle".into(),
                &settings_actions,
            )
        }
        Screen::Search => {
            render_settings(frame, body, app, targets);
            (
                format!("Search: {}", app.query),
                &[
                    ("Keep filter", KeyCode::Enter),
                    ("Clear", KeyCode::Esc),
                    ("Save", KeyCode::F(10)),
                ],
            )
        }
        Screen::Presets => {
            let mut state = ListState::default().with_selected(Some(app.preset));
            let block = panel("Presets", true);
            let inner = block.inner(body);
            let list = List::new(PRESETS.iter().map(|(label, _)| *label))
                .block(block)
                .highlight_style(highlight())
                .highlight_symbol("> ");
            frame.render_stateful_widget(list, body, &mut state);
            click_rows(targets, inner, state.offset(), PRESETS.len(), Click::Preset);
            (
                "↑↓ Move or click a preset".into(),
                &[("Apply", KeyCode::Enter), ("Back", KeyCode::Esc)],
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
                ("APP_EDIT", "edit"),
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
                "make produces: {artifacts}\nISO applications: {}\nISO startup script: {}\n\nChanges from defaults\n",
                if names.is_empty() {
                    "None".into()
                } else {
                    names.join(", ")
                },
                if enabled("BUNDLE_STARTUP_SH") {
                    "boot/startup.sh"
                } else {
                    "None"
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
                    .block(panel("Review & save", false)),
                body,
            );
            (
                String::new(),
                &[
                    ("Save & exit", KeyCode::Enter),
                    ("Save", KeyCode::F(10)),
                    ("Back", KeyCode::Esc),
                ],
            )
        }
        Screen::Reset => {
            frame.render_widget(
                Paragraph::new(
                    "Restore default settings?\nThis replaces the draft. Press F10 to save.",
                )
                .wrap(Wrap { trim: true })
                .block(panel("Reset", false)),
                body,
            );
            (
                String::new(),
                &[
                    ("Restore defaults", KeyCode::Enter),
                    ("Cancel", KeyCode::Esc),
                ],
            )
        }
        Screen::Discard => {
            frame.render_widget(
                Paragraph::new("Discard unsaved changes and quit?").block(panel("Quit", false)),
                body,
            );
            (
                String::new(),
                &[
                    ("Discard & quit", KeyCode::Enter),
                    ("Return to editing", KeyCode::Esc),
                ],
            )
        }
    };
    let message = if !app.error.is_empty() {
        Paragraph::new(app.error.as_str()).style(Style::default().fg(Color::Red))
    } else if !app.status.is_empty() {
        Paragraph::new(app.status.as_str())
    } else {
        Paragraph::new(hint).wrap(Wrap { trim: true })
    };
    frame.render_widget(message, Rect::new(footer.x, footer.y, footer.width, 1));
    let actions: Vec<_> = actions
        .iter()
        .enumerate()
        .map(|(index, &(label, code))| {
            let style = if index == 0 {
                Style::default().fg(Color::Cyan).bold()
            } else {
                Style::default()
            };
            let action = Line::from(vec![
                Span::styled(code.to_string(), highlight()),
                Span::raw(" "),
                Span::styled(label, style),
            ]);
            (action, code)
        })
        .collect();
    let action_width: usize = actions.iter().map(|(action, _)| action.width()).sum();
    let spare_width = usize::from(footer.width).saturating_sub(action_width);
    let gap = (spare_width / actions.len().saturating_sub(1).max(1)).clamp(1, 3) as u16;
    let mut x = footer.x;
    for (action, code) in actions {
        let width = action.width() as u16;
        if width > footer.right().saturating_sub(x) {
            break;
        }
        let area = Rect::new(x, footer.y + 1, width, 1);
        frame.render_widget(Paragraph::new(action), area);
        targets.push((area, Click::Key(code)));
        x += width + gap;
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
            [(80, 24, (17, 4), (5, 8)), (120, 32, (4, 5), (29, 5))]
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
    fn wide_layout_has_room_for_settings_and_keeps_actions_nearby() {
        let mut app = App::new(".config".into(), "").unwrap();
        app.category = 2;
        let mut terminal = Terminal::new(TestBackend::new(200, 50)).unwrap();
        let mut targets = ClickTargets::new();
        terminal
            .draw(|frame| render(frame, &mut app, &mut targets))
            .unwrap();

        let display = terminal.backend().to_string();
        let iso_row = display
            .lines()
            .find(|line| line.contains("Build an ISO alongside the ELF"))
            .unwrap();
        assert!(iso_row.find("ELF").unwrap() < iso_row.find("Off").unwrap());
        assert!(display.contains("virtual CD."));
        let save = targets
            .iter()
            .find(|(_, click)| matches!(click, Click::Key(KeyCode::F(10))))
            .unwrap()
            .0;
        assert_eq!((save.x, save.y), (20, 25));
        let buffer = terminal.backend().buffer();
        let shortcut = buffer.cell((save.x, save.y)).unwrap();
        let label = buffer.cell((save.right() - 4, save.y)).unwrap();
        assert_eq!((shortcut.symbol(), label.symbol()), ("F", "S"));
        assert!(shortcut.modifier.contains(Modifier::REVERSED));
        assert!(!label.modifier.contains(Modifier::REVERSED));
    }

    #[test]
    fn every_screen_renders_clickable_key_badges_and_action_labels() {
        use KeyCode::{Char, Enter, Esc, F};
        type FooterCase = (Screen, &'static str, &'static [(&'static str, KeyCode)]);
        let cases: &[FooterCase] = &[
            (
                Screen::Settings,
                "",
                &[
                    ("Save", F(10)),
                    ("Review", F(2)),
                    ("Presets", F(3)),
                    ("Reset", F(4)),
                    ("Find", Char('/')),
                    ("Quit", Esc),
                ],
            ),
            (
                Screen::Settings,
                "dhcp",
                &[
                    ("Save", F(10)),
                    ("Review", F(2)),
                    ("Presets", F(3)),
                    ("Reset", F(4)),
                    ("Find", Char('/')),
                    ("Clear", Esc),
                ],
            ),
            (
                Screen::Search,
                "dhcp",
                &[("Keep filter", Enter), ("Clear", Esc), ("Save", F(10))],
            ),
            (Screen::Presets, "", &[("Apply", Enter), ("Back", Esc)]),
            (
                Screen::Review,
                "",
                &[("Save & exit", Enter), ("Save", F(10)), ("Back", Esc)],
            ),
            (
                Screen::Reset,
                "",
                &[("Restore defaults", Enter), ("Cancel", Esc)],
            ),
            (
                Screen::Discard,
                "",
                &[("Discard & quit", Enter), ("Return to editing", Esc)],
            ),
        ];
        for (width, height, footer_row) in [
            (58, 17, 16),
            (63, 24, 22),
            (64, 24, 22),
            (65, 24, 22),
            (80, 24, 22),
            (200, 50, 25),
        ] {
            let mut terminal = Terminal::new(TestBackend::new(width, height)).unwrap();
            let mut app = App::new(".config".into(), "").unwrap();
            let mut targets = ClickTargets::new();
            for &(screen, query, expected) in cases {
                app.screen = screen;
                app.query = query.into();
                terminal
                    .draw(|frame| render(frame, &mut app, &mut targets))
                    .unwrap();
                let buttons: Vec<_> = targets
                    .iter()
                    .filter_map(|(area, click)| match click {
                        Click::Key(code) => Some((*area, *code)),
                        _ => None,
                    })
                    .collect();
                assert_eq!(buttons.len(), expected.len());
                let buffer = terminal.backend().buffer();
                for ((area, code), &(label, key)) in buttons.into_iter().zip(expected) {
                    assert_eq!(code, key);
                    assert_eq!(area.y, footer_row);
                    let cells: Vec<_> = (area.x..area.right())
                        .map(|x| buffer.cell((x, area.y)).unwrap())
                        .collect();
                    let shortcut = key.to_string();
                    let styled_as_shortcut =
                        |cell: &&ratatui::buffer::Cell| cell.modifier.contains(Modifier::REVERSED);
                    assert_eq!(
                        cells.iter().map(|cell| cell.symbol()).collect::<String>(),
                        format!("{shortcut} {label}")
                    );
                    assert!(cells[..shortcut.len()].iter().all(styled_as_shortcut));
                    assert!(!cells[shortcut.len()..].iter().any(styled_as_shortcut));
                }
            }
        }
    }

    #[test]
    fn f10_saves_in_place_and_only_clears_dirty_state_on_success() {
        let temporary = Command::new("mktemp").arg("-d").output().unwrap();
        assert!(temporary.status.success());
        let directory = PathBuf::from(
            std::str::from_utf8(&temporary.stdout)
                .unwrap()
                .trim_end_matches('\n'),
        );
        let parent = directory.join("config");
        let path = parent.join("settings");
        let mut app = App::new(path.clone(), "").unwrap();
        let save_key = KeyEvent::new(KeyCode::F(10), KeyModifiers::NONE);
        app.toggle();
        assert!(!app.key(save_key));
        assert!(!app.error.is_empty());
        assert_ne!(app.original, config_text(&app.settings));

        fs::create_dir(&parent).unwrap();
        assert!(!app.key(save_key));
        assert!(app.screen == Screen::Settings);
        assert!(app.status.starts_with("Saved "));
        assert_eq!(fs::read_to_string(&path).unwrap(), app.original);
        assert!(app.original.contains("DHCP_BOOT=n"));
        assert!(app.key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE)));
        fs::remove_file(path).unwrap();
        fs::remove_dir(parent).unwrap();
        fs::remove_dir(directory).unwrap();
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
    fn serial_console_is_off_by_default_and_describes_the_connection() {
        let mut app = App::new(".config".into(), "").unwrap();
        app.category = app
            .categories
            .iter()
            .position(|category| category == "Boot & image")
            .unwrap();
        let serial = app
            .visible()
            .iter()
            .position(|&index| app.settings[index].key == "SERIAL_ONLY")
            .unwrap();
        app.list.select(Some(serial));

        let view = screen(&mut app, 58, 17);
        assert!(view.contains("Serial-only console"));
        assert!(view.contains("COM1"));
        assert!(view.contains("PS/2"));
        assert!(view.contains("115200 baud, 8N1"));
        assert!(view.contains("Default: Off"));

        app.key(KeyEvent::new(KeyCode::Char(' '), KeyModifiers::NONE));
        assert!(config_text(&app.settings).contains("SERIAL_ONLY=y\n"));
    }

    #[test]
    fn framebuffer_preference_survives_serial_only_mode() {
        let mut app = App::new(".config".into(), "SERIAL_ONLY=y\n").unwrap();
        app.category = app
            .categories
            .iter()
            .position(|category| category == "Boot & image")
            .unwrap();
        let row = app
            .visible()
            .iter()
            .position(|&index| app.settings[index].key == "FRAMEBUFFER_CONSOLE")
            .unwrap();
        app.list.select(Some(row));
        let framebuffer = |settings: &[Setting]| {
            let setting = settings
                .iter()
                .find(|setting| setting.key == "FRAMEBUFFER_CONSOLE")
                .unwrap();
            (setting.requested, setting.effective)
        };
        assert_eq!(framebuffer(&app.settings), (true, false));
        assert!(screen(&mut app, 80, 24).contains("Disabled by serial-only console"));
        app.toggle();
        assert_eq!(framebuffer(&app.settings), (true, false));
        let saved = config_text(&app.settings);
        assert_eq!(framebuffer(&resolve(&saved).unwrap()), (true, false));
        let restored = saved.replace("SERIAL_ONLY=y", "SERIAL_ONLY=n");
        assert!(app.set_config(&restored));
        assert_eq!(framebuffer(&app.settings), (true, true));
        app.toggle();
        let disabled = config_text(&app.settings);
        assert_eq!(framebuffer(&resolve(&disabled).unwrap()), (false, false));
    }

    #[test]
    fn storage_driver_presets() {
        for (name, config) in PRESETS {
            let settings = resolve(config).unwrap();
            for key in ["ATA", "VIRTIO_BLK", "NVME", "AHCI"] {
                let enabled = settings.iter().find(|s| s.key == key).unwrap().effective;
                let expected = match key {
                    "ATA" => name != "QEMU",
                    "VIRTIO_BLK" => true,
                    _ => name != "QEMU",
                };
                assert_eq!(enabled, expected, "{name}: {key}");
            }
        }
    }

    #[test]
    fn full_image_preset_enables_all_drivers_and_bundles_all_apps() {
        let mut app = App::new(
            ".config".into(),
            concat!(
                "DHCP_BOOT=n\nVIRTIO_NET=n\nE1000=n\nRTL8168H=n\n",
                "ATA=n\nVIRTIO_BLK=n\nNVME=n\nAHCI=n\nSERIAL_ONLY=y\n",
            ),
        )
        .unwrap();
        let press = |code| KeyEvent::new(code, KeyModifiers::NONE);

        app.key(press(KeyCode::F(3)));
        assert!(screen(&mut app, 80, 24).contains("Full image"));
        app.key(press(KeyCode::Down));
        app.key(press(KeyCode::Down));
        app.key(press(KeyCode::Enter));
        assert!(app.settings.iter().all(|setting| setting.effective
            == !matches!(
                setting.key.as_str(),
                "SERIAL_ONLY" | "BUNDLE_STARTUP_SH" | "AZERTY"
            )));

        app.key(press(KeyCode::F(2)));
        let review = screen(&mut app, 80, 24);
        assert!(review.contains("make produces: ELF + ISO"));
        assert!(review.contains("ISO applications: hello, hexdump, mandelbrot, edit"));
        assert!(review.contains("ISO startup script: None"));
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
        app.key(press(KeyCode::Enter));
        assert_eq!(config_text(&app.settings), app.original);
        app.key(press(KeyCode::F(3)));
        app.key(press(KeyCode::Down));
        app.key(press(KeyCode::Enter));
        let config = config_text(&app.settings);
        assert!(config.contains("E1000=n\n"));
        assert!(config.contains("ATA=n\n"));
        assert!(config.contains("NVME=n\n"));
        assert!(config.contains("AHCI=n\n"));
        assert!(config.contains("VIRTIO_NET=y\n"));
        assert!(config.contains("VIRTIO_BLK=y\n"));
        assert!(config.contains("CPU_FREQUENCY=y\n"));
        assert!(config.contains("CPU_BOOST=n\n"));
        assert!(!app.key(press(KeyCode::Esc)));
        assert!(app.query.is_empty());
        assert!(!app.key(press(KeyCode::Esc)));
        assert!(app.screen == Screen::Discard);
        assert!(app.key(press(KeyCode::Enter)));
        assert!(app.original.contains("E1000=y\n"));
    }

    #[test]
    fn tiny_c_is_enabled_only_in_full_image() {
        for (name, config) in PRESETS {
            let settings = resolve(config).unwrap();
            let tiny_c = settings
                .iter()
                .find(|setting| setting.key == "TINY_C")
                .unwrap();
            assert_eq!(tiny_c.category, "Boot & image");
            assert_eq!(tiny_c.effective, name == "Full image");
        }
    }

    #[test]
    fn optional_usb_and_network_drivers_follow_the_presets() {
        for (name, config) in PRESETS {
            let settings = resolve(config).unwrap();
            for key in ["RTL8139", "USB_ECM", "USB_HUB", "AZERTY"] {
                let option = settings.iter().find(|setting| setting.key == key).unwrap();
                assert!(!option.default);
                assert_eq!(option.effective, name == "Full image" && key != "AZERTY");
            }
        }
        for driver in ["RTL8139", "USB_ECM"] {
            let config =
                format!("E1000=n\nVIRTIO_NET=n\n{driver}=y\nSERIAL_ONLY=y\nAZERTY=y\nUSB_HUB=y\n");
            let settings = resolve(&config).unwrap();
            let enabled = |key| settings.iter().any(|s| s.key == key && s.effective);
            assert!(enabled("DHCP_BOOT"));
            assert_eq!(enabled("USB_HUB"), driver == "USB_ECM");
            assert!(!enabled("USB_KEYBOARD") && !enabled("AZERTY"));
        }
    }

    #[test]
    fn intel_pch_ethernet_is_opt_in_and_supports_dhcp_on_its_own() {
        for (name, config) in PRESETS {
            let settings = resolve(config).unwrap();
            let intel = settings
                .iter()
                .find(|setting| setting.key == "I219")
                .unwrap();
            assert_eq!(intel.category, "Drivers");
            assert_eq!(intel.effective, name == "Full image");
        }

        for (value, expected) in [("n", false), ("y", true)] {
            let settings = resolve(&format!(
                "E1000=n\nVIRTIO_NET=n\nRTL8168H=n\nI219={value}\n"
            ))
            .unwrap();
            let dhcp = settings
                .iter()
                .find(|setting| setting.key == "DHCP_BOOT")
                .unwrap();
            assert_eq!(dhcp.effective, expected);
        }
    }

    #[test]
    fn realtek_defaults_off_outside_full_image_and_supports_dhcp_on_its_own() {
        for (name, config) in PRESETS {
            let settings = resolve(config).unwrap();
            let realtek = settings
                .iter()
                .find(|setting| setting.key == "RTL8168H")
                .unwrap();
            assert_eq!(realtek.category, "Drivers");
            assert_eq!(realtek.effective, name == "Full image");
        }

        for (value, expected) in [("n", false), ("y", true)] {
            let settings = resolve(&format!("E1000=n\nVIRTIO_NET=n\nRTL8168H={value}\n")).unwrap();
            let dhcp = settings
                .iter()
                .find(|setting| setting.key == "DHCP_BOOT")
                .unwrap();
            assert_eq!(dhcp.effective, expected);
        }
    }

    #[test]
    fn cpu_features_are_independent_and_qemu_keeps_frequency_reporting() {
        let settings = resolve("CPU_FREQUENCY=n\nCPU_BOOST=y\n").unwrap();
        let frequency = settings
            .iter()
            .find(|setting| setting.key == "CPU_FREQUENCY")
            .unwrap();
        let boost = settings
            .iter()
            .find(|setting| setting.key == "CPU_BOOST")
            .unwrap();
        assert_eq!(frequency.category, "CPU & power");
        assert!(!frequency.effective);
        assert!(boost.effective);
        assert_eq!(PRESETS[1].0, "QEMU");
        let qemu = resolve(PRESETS[1].1).unwrap();
        assert!(
            qemu.iter()
                .find(|setting| setting.key == "CPU_FREQUENCY")
                .unwrap()
                .effective
        );
        assert!(
            !qemu
                .iter()
                .find(|setting| setting.key == "CPU_BOOST")
                .unwrap()
                .effective
        );
    }

    #[test]
    fn f4_asks_before_replacing_the_draft() {
        let mut app = App::new(".config".into(), "E1000=n\n").unwrap();
        let saved = app.original.clone();
        let press = |code| KeyEvent::new(code, KeyModifiers::NONE);
        app.toggle();
        let draft = config_text(&app.settings);

        app.key(press(KeyCode::F(4)));
        assert!(app.screen == Screen::Reset);
        let prompt = screen(&mut app, 58, 17);
        assert!(prompt.contains("Restore default settings?"));
        assert!(prompt.contains("This replaces the draft. Press F10 to save."));
        assert!(prompt.contains("Restore defaults"));
        assert_eq!(config_text(&app.settings), draft);
        app.key(press(KeyCode::Esc));
        assert!(app.screen == Screen::Settings);
        assert_eq!(config_text(&app.settings), draft);

        app.key(press(KeyCode::F(4)));
        app.key(press(KeyCode::Enter));
        assert!(app.screen == Screen::Settings);
        assert!(
            app.settings
                .iter()
                .all(|setting| setting.requested == setting.default)
        );
        assert_eq!(app.original, saved);
        app.key(press(KeyCode::F(4)));
        assert!(app.screen == Screen::Settings);
        assert_eq!(app.status, "Settings already match the defaults.");
    }
}
