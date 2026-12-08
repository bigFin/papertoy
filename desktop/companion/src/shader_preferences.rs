//! The selected Library item's recommendation editor. Drafts are local to the
//! exact source path and never feed Apply until explicitly saved.
use crate::{
    render_preferences::{parse, source_key},
    settings::Settings,
};
use papertoy_profile_store::RenderPreferences;
use rune::{El, LiveRegion, TextEdit, Tx, col, row, text, tok::space};
use rune_kit::{Button, ButtonVariant, Kit, TextInput};
use std::{collections::BTreeMap, path::Path};

struct Draft {
    size: TextEdit,
    rate: TextEdit,
    notice: String,
}

impl From<RenderPreferences> for Draft {
    fn from(prefs: RenderPreferences) -> Self {
        Self {
            size: TextEdit::new(
                prefs
                    .resolution
                    .map_or_else(String::new, |[w, h]| format!("{w}x{h}")),
            ),
            rate: TextEdit::new(
                prefs
                    .fps_cap
                    .map_or_else(String::new, |fps| fps.to_string()),
            ),
            notice: String::new(),
        }
    }
}

impl Draft {
    fn preferences(&self) -> Result<RenderPreferences, &'static str> {
        let (size, rate) = (self.size.text.trim(), self.rate.text.trim());
        parse(
            (!size.is_empty()).then_some(size),
            (!rate.is_empty()).then_some(rate),
        )
    }
}

#[derive(Default)]
pub struct Editor {
    expanded: Option<String>,
    drafts: BTreeMap<String, Draft>,
}

fn toggle(s: &mut Settings, key: &str) {
    let editor = &mut s.shader_preferences;
    if editor.expanded.as_deref() == Some(key) {
        editor.expanded = None;
    } else {
        editor
            .drafts
            .entry(key.to_owned())
            .or_insert_with(|| s.render_preferences.recommendation(Path::new(key)).into());
        editor.expanded = Some(key.to_owned());
    }
}

fn save(s: &mut Settings, key: &str, clear: bool) {
    if s.available().and_then(|path| source_key(path)) != Some(key) {
        return;
    }
    let draft = s
        .shader_preferences
        .drafts
        .get_mut(key)
        .expect("mounted editor");
    let prefs = if clear {
        RenderPreferences::default()
    } else {
        match draft.preferences() {
            Ok(prefs) => prefs,
            Err(message) => {
                draft.notice = message.into();
                return;
            }
        }
    };
    match s
        .render_preferences
        .save_recommendation(Path::new(key), prefs)
    {
        Ok(()) => {
            if clear {
                *draft = prefs.into();
            }
            draft.notice = if prefs == RenderPreferences::default() {
                "Preferences cleared. Wallpaper unchanged."
            } else {
                "Preferences saved. Wallpaper unchanged."
            }
            .into();
        }
        Err(message) => draft.notice = message,
    }
}

fn button(k: &Kit, label: &str, callback: impl Fn(&mut Settings, &mut Tx) + 'static) -> El {
    Button::new(label)
        .variant(ButtonVariant::GhostMuted)
        .on_press_tx(callback)
        .build(k)
        .press_on_return()
}

pub fn view(s: &Settings, k: &Kit) -> Option<El> {
    let path = s.available()?;
    let key = source_key(path)?.to_owned();
    let editor = &s.shader_preferences;
    let expanded = editor.expanded.as_deref() == Some(&key);
    let caption = |v: &str| text(v).font(k.ty.ui).color(k.c.text_muted).wrap();
    let opened = key.clone();
    let disclosure = button(k, "Shader render preferences", move |s, _| {
        toggle(s, &opened)
    })
    .expanded(expanded)
    .justify_start();
    let mut panel = col()
        .w_full()
        .gap(space::S1)
        .key(format!("shader-preferences:{key}"))
        .child(disclosure.key("shader-render-preferences"));
    if !expanded {
        return Some(panel);
    }
    let draft = &editor.drafts[&key];
    let size_key = key.clone();
    let rate_key = key.clone();
    let size_notice = key.clone();
    let rate_notice = key.clone();
    let clear_key = key.clone();
    panel = panel
        .child(caption(
            "Recommendations for this file. Leave either field blank to use Wallpaper defaults.",
        ))
        .child(
            row()
                .flex_wrap()
                .gap(space::S3)
                .child(
                    col()
                        .gap(space::S1)
                        .child(caption("Preferred resolution"))
                        .child(
                            TextInput::new(&draft.size)
                                .label("Preferred render width x height")
                                .placeholder("e.g. 1280x720")
                                .width(Some(154.))
                                .on_edit(move |s: &mut Settings| {
                                    &mut s
                                        .shader_preferences
                                        .drafts
                                        .get_mut(&size_key)
                                        .unwrap()
                                        .size
                                })
                                .on_change(move |s: &mut Settings, _| {
                                    s.shader_preferences
                                        .drafts
                                        .get_mut(&size_notice)
                                        .unwrap()
                                        .notice
                                        .clear();
                                })
                                .build(k)
                                .key("preferred-size"),
                        ),
                )
                .child(
                    col()
                        .gap(space::S1)
                        .child(caption("Preferred FPS cap"))
                        .child(
                            TextInput::new(&draft.rate)
                                .label("Preferred frames per second")
                                .placeholder("1 to 360")
                                .width(Some(112.))
                                .on_edit(move |s: &mut Settings| {
                                    &mut s
                                        .shader_preferences
                                        .drafts
                                        .get_mut(&rate_key)
                                        .unwrap()
                                        .rate
                                })
                                .on_change(move |s: &mut Settings, _| {
                                    s.shader_preferences
                                        .drafts
                                        .get_mut(&rate_notice)
                                        .unwrap()
                                        .notice
                                        .clear();
                                })
                                .build(k)
                                .key("preferred-fps"),
                        ),
                ),
        )
        .child(
            row()
                .flex_wrap()
                .gap(space::S2)
                .child(
                    button(k, "Save preferences", move |s, tx| {
                        save(s, &key, false);
                        tx.scroll_into_view("shader-preferences-status");
                    })
                    .key("save-render-preferences"),
                )
                .child(
                    button(k, "Clear preferences", move |s, tx| {
                        save(s, &clear_key, true);
                        tx.scroll_into_view("shader-preferences-status");
                    })
                    .key("clear-render-preferences"),
                ),
        );
    if let Some(message) = s
        .render_preferences
        .error()
        .or((!draft.notice.is_empty()).then_some(&draft.notice))
    {
        panel = panel.child(
            caption(message)
                .key("shader-preferences-status")
                .live_region(LiveRegion::Polite),
        );
    }
    Some(panel)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{catalog::Listing, render_preferences::Store};
    use std::{path::PathBuf, sync::Arc};

    #[test]
    fn drafts_are_isolated_and_only_a_valid_explicit_save_publishes() {
        let tmp = tempfile::tempdir().unwrap();
        let a = "/one/Same.glsl";
        let b = "/two/Same.glsl";
        let mut s = Settings {
            render_preferences: Store::load(&tmp.path().join("private")),
            ..Default::default()
        };
        s.refresh(Arc::new(Listing {
            files: vec![a.into(), b.into()],
            ..Default::default()
        }));
        s.choose_shader(PathBuf::from(a));
        toggle(&mut s, a);
        s.shader_preferences.drafts.get_mut(a).unwrap().rate = TextEdit::new("361");
        save(&mut s, a, false);
        assert!(s.shader_preferences.drafts[a].notice.contains("1 to 360"));
        assert_eq!(
            s.render_preferences.recommendation(Path::new(a)).fps_cap,
            None
        );
        s.choose_shader(PathBuf::from(b));
        toggle(&mut s, b);
        assert!(s.shader_preferences.drafts[b].rate.text.is_empty());
        save(&mut s, a, true); // a stale editor action must not affect either path
        assert_eq!(s.shader_preferences.drafts[a].rate.text, "361");
        s.choose_shader(PathBuf::from(a));
        toggle(&mut s, a);
        s.shader_preferences.drafts.get_mut(a).unwrap().rate = TextEdit::new("30");
        assert_eq!(
            s.render_preferences.recommendation(Path::new(a)).fps_cap,
            None
        );
        save(&mut s, a, false);
        assert_eq!(
            s.render_preferences.recommendation(Path::new(a)).fps_cap,
            Some(30)
        );
        assert_eq!(
            s.render_preferences.recommendation(Path::new(b)).fps_cap,
            None
        );
    }
}
