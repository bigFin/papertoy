//! Target membership is independent of the connector whose preferences are being edited.
use crate::render_preferences::{self, Policy};
use crate::settings::{Preference, Settings};
use papertoy_profile_store::{DisplayTarget, RenderPreferences};
use rune::tok::space;
use rune::{El, TextEdit, col, row, text};
use rune_kit::{Button, ButtonVariant, Kit, TextInput};

pub fn names(displays: &[rune::Display]) -> Vec<String> {
    let mut monitors = displays.to_vec();
    monitors.sort_by_key(|d| (!d.primary, d.position));
    monitors
        .into_iter()
        .filter_map(|d| d.name)
        .filter(|n| crate::wire::valid_output(n))
        .collect()
}

#[derive(Default)]
pub struct Draft {
    custom: bool,
    capped: bool,
    size: TextEdit,
    rate: TextEdit,
}
impl From<RenderPreferences> for Draft {
    fn from(p: RenderPreferences) -> Self {
        Self {
            custom: p.resolution.is_some(),
            capped: p.fps_cap.is_some(),
            size: TextEdit::new(
                p.resolution
                    .map_or_else(String::new, |[w, h]| format!("{w}x{h}")),
            ),
            rate: TextEdit::new(p.fps_cap.map_or_else(String::new, |f| f.to_string())),
        }
    }
}
impl Draft {
    pub fn preferences(&self) -> Result<RenderPreferences, &'static str> {
        render_preferences::parse(
            self.custom.then_some(&self.size.text),
            self.capped.then_some(&self.rate.text),
        )
    }
}
pub(crate) fn choice(
    k: &Kit,
    label: &str,
    selected: bool,
    act: impl Fn(&mut Settings) + 'static,
) -> El {
    choice_with_tx(k, label, selected, move |s, _| act(s))
}
fn choice_with_tx(
    k: &Kit,
    label: &str,
    selected: bool,
    act: impl Fn(&mut Settings, &mut rune::Tx) + 'static,
) -> El {
    Button::new(label)
        .variant(if selected {
            ButtonVariant::Neutral
        } else {
            ButtonVariant::GhostMuted
        })
        .pressed(selected)
        .on_press_tx(act)
        .build(k)
        .key(format!("display-choice:{label}"))
        .press_on_return()
}
fn active(s: &mut Settings) -> &mut Draft {
    match &s.editing_name {
        Some(name) => s.override_drafts.get_mut(name).expect("selected editor"),
        None => &mut s.display_draft,
    }
}
fn mark_render_edit(s: &mut Settings) {
    s.edit_preference(if s.editing_name.is_some() {
        Preference::Overrides
    } else {
        Preference::Render
    });
}
fn set_target(s: &mut Settings, target: DisplayTarget) {
    if s.output.as_ref() != Some(&target) {
        s.edit_preference(Preference::Target);
        s.output = Some(target);
    }
}
fn set_custom(s: &mut Settings, value: bool) {
    if active(s).custom != value {
        mark_render_edit(s);
        active(s).custom = value;
    }
}
fn set_capped(s: &mut Settings, value: bool) {
    if active(s).capped != value {
        mark_render_edit(s);
        active(s).capped = value;
    }
}

pub fn view(s: &Settings, k: &Kit) -> El {
    let caption = |v: &str| text(v).font(k.ty.ui).color(k.c.text_muted).wrap();
    let editing = s.editing_name.as_ref();
    let d = editing.map_or(&s.display_draft, |n| &s.override_drafts[n]);
    let mut targets = row().flex_wrap().gap(space::S2);
    for output in &s.outputs {
        let target = DisplayTarget::Named(output.clone());
        targets = targets.child(choice(
            k,
            if output == "All Displays" {
                "Connector: All Displays"
            } else {
                output
            },
            Some(&target) == s.output.as_ref(),
            move |s| set_target(s, target.clone()),
        ));
    }
    if let Some(DisplayTarget::Named(target)) = &s.output
        && !s.outputs.contains(target)
    {
        targets = targets.child(caption(&format!("Unavailable: {target} (still selected)")));
    }
    let mut sizes = row()
        .flex_wrap()
        .gap(8.)
        .child(choice(
            k,
            if editing.is_some() {
                "Inherit size"
            } else {
                "Native"
            },
            !d.custom,
            |s| set_custom(s, false),
        ))
        .child(choice(k, "Custom", d.custom, |s| set_custom(s, true)));
    if d.custom {
        sizes = sizes.child(
            TextInput::new(&d.size)
                .label("Render width x height")
                .placeholder("1280x720")
                .width(Some(120.))
                .on_edit(|s: &mut Settings| &mut active(s).size)
                .on_change(|s: &mut Settings, _| mark_render_edit(s))
                .build(k)
                .key("render-size"),
        );
    }
    let mut rates = row()
        .flex_wrap()
        .gap(8.)
        .child(choice(
            k,
            if editing.is_some() {
                "Inherit rate"
            } else {
                "Display rate"
            },
            !d.capped,
            |s| set_capped(s, false),
        ))
        .child(choice(k, "FPS cap", d.capped, |s| set_capped(s, true)));
    if d.capped {
        rates = rates.child(
            TextInput::new(&d.rate)
                .label("Frames per second")
                .placeholder("1 to 360")
                .width(Some(110.))
                .on_edit(|s: &mut Settings| &mut active(s).rate)
                .on_change(|s: &mut Settings, _| mark_render_edit(s))
                .build(k)
                .key("fps-cap"),
        );
    }
    let mut selector = row().gap(8.).flex_wrap();
    if s.editing_overrides {
        selector = selector.child(
            choice_with_tx(k, "Defaults", editing.is_none(), |s, tx| {
                s.editing_overrides = false;
                s.editing_name = None;
                tx.focus("display-overrides", true);
            })
            .key("display-overrides"),
        );
        let mut connectors = col().gap(3.);
        for name in s
            .outputs
            .iter()
            .chain(s.override_drafts.keys().filter(|n| !s.outputs.contains(n)))
        {
            let label = if s.outputs.contains(name) {
                name.clone()
            } else {
                format!("{name} (disconnected)")
            };
            let key = name.clone();
            connectors = connectors.child(
                choice(k, &label, editing == Some(name), move |s| {
                    s.override_drafts.entry(key.clone()).or_default();
                    s.editing_name = Some(key.clone());
                })
                .key(format!("override:{name}")),
            );
        }
        selector = selector.child(connectors);
    } else {
        selector = selector
            .child(
                choice(
                    k,
                    "All Displays",
                    s.output == Some(DisplayTarget::All),
                    |s| set_target(s, DisplayTarget::All),
                )
                .key("display-policy:all"),
            )
            .child(targets);
        if s.output == Some(DisplayTarget::All) {
            selector = selector.child(
                choice_with_tx(k, "Overrides", false, |s, tx| {
                    s.editing_overrides = true;
                    tx.focus("display-overrides", true);
                })
                .key("display-overrides"),
            );
        }
    }
    col()
        .w_full()
        .gap(space::S1)
        .child(
            text("Display settings")
                .role("heading")
                .font(k.ty.body_medium)
                .color(k.c.text_base),
        )
        .child(caption(if s.editing_overrides {
            "Per-display overrides · choose a connector to edit"
        } else {
            "Apply to"
        }))
        .child(selector)
        .child(
            row()
                .flex_wrap()
                .gap(space::S6)
                .child(
                    col()
                        .gap(space::S1)
                        .child(caption("Render resolution"))
                        .child(sizes),
                )
                .child(
                    col()
                        .gap(space::S1)
                        .child(caption("Frame rate"))
                        .child(rates),
                ),
        )
        .children(editing.is_none().then(|| {
            col().gap(space::S1)
                .child(
                    row().flex_wrap().gap(space::S2)
                        .child(choice(k, "Use shader preferences", s.render_policy == Policy::UseShader, |s| {
                            s.render_policy = Policy::UseShader;
                        }))
                        .child(choice(k, "Override with display defaults", s.render_policy == Policy::Override, |s| {
                            s.render_policy = Policy::Override;
                        })),
                )
                .child(caption("Missing shader preferences use the display defaults. Per-display overrides take priority. Resolution does not change the monitor mode."))
        }))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn hidden_fields_do_not_apply_and_malformed_fields_are_rejected() {
        let mut d = Draft {
            custom: true,
            capped: true,
            ..Default::default()
        };
        d.rate = TextEdit::new("30");
        for size in [
            "320",
            "320x",
            "0x1",
            "1x-1",
            "8x8x8",
            "8192x8192",
            "4294967295x8",
            "1x1 --output DP-2",
        ] {
            d.size = TextEdit::new(size);
            assert!(d.preferences().is_err(), "{size}");
        }
        d.custom = false;
        for rate in ["", "0", "361", "-1", "30.5", "+30", "nan"] {
            d.rate = TextEdit::new(rate);
            assert!(d.preferences().is_err(), "{rate}");
        }
        d.capped = false;
        assert_eq!(d.preferences().unwrap(), RenderPreferences::default());
        let p = RenderPreferences {
            resolution: Some([7680, 4320]),
            fps_cap: Some(360),
        };
        assert_eq!(Draft::from(p).preferences().unwrap(), p);
    }
}
