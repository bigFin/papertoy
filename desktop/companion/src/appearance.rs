use rune::color::hex;
use rune_kit::Kit;
use std::sync::OnceLock;

const GROUND_OPACITY: f32 = 0.9;

/// OpenCode Rune's Osaka Jade palette, with the transparent variant's 90% ground.
/// Keep Rune Kit's component geometry, typography, and interaction behavior.
pub fn kit(dark: bool, reduced_transparency: bool) -> &'static Kit {
    static KITS: [OnceLock<Kit>; 8] = [const { OnceLock::new() }; 8];
    let srgb = rune::theme::blends_srgb();
    let index = usize::from(dark) * 4 + usize::from(reduced_transparency) * 2 + usize::from(srgb);
    KITS[index].get_or_init(|| build(dark, reduced_transparency))
}

fn build(dark: bool, reduced_transparency: bool) -> Kit {
    let mut k = rune_theme_opencode::kit(dark).clone();
    let pick = |light, dark_value| hex(if dark { dark_value } else { light }).unwrap();
    let c = &mut k.c;
    c.bg_base = pick("#f6f5dd", "#111c18");
    c.page = c.bg_base.alpha(if dark && !reduced_transparency {
        GROUND_OPACITY
    } else {
        1.0
    });
    c.bg_deep = pick("#efeed3", "#07100d");
    c.layer_01 = pick("#efeed3", "#1e2925");
    c.layer_02 = pick("#e7e5c8", "#283430");
    c.layer_03 = pick("#dfdebf", "#34403c");
    c.layer_04 = pick("#d0cfb1", "#53605b");
    c.bg_contrast = pick("#132c24", "#53605b");
    c.bg_accent = pick("#007d68", "#237e78");
    c.bg_button_neutral = pick("#f6f5dd", "#ffffff0f");
    c.bg_inverse = pick("#0a1e17", "#f9fafa");
    c.text_base = pick("#111c18", "#c1c497");
    // The Rex/OpenCode transparent variant lifts muted text over the tinted ground.
    c.text_muted = pick("#53685b", "#8b9d92");
    c.text_faint = c.text_muted;
    c.text_accent = pick("#007d68", "#92d2ca");
    c.text_inverse = pick("#f6f5dd", "#111c18");
    c.text_contrast = pick("#f6f5dd", "#f9fafa");
    c.icon_base = pick("#2f433c", "#b3bab7");
    c.icon_muted = c.text_muted;
    c.icon_faint = c.text_muted;
    c.icon_accent = c.text_accent;
    c.border_focus = pick("#007d68", "#92d2ca");
    c.text_strong = c.text_base;
    c.text_weak = c.text_muted;
    c.std_text = c.text_base;
    c.std_icon = c.icon_base;
    c.surface_base = c.bg_base;
    c.surface_weak = c.layer_01;
    c.surface_raised = c.layer_02;
    c.surface_raised_base = c.layer_01;
    c.surface_raised_hover = c.layer_02;
    c.surface_float = c.layer_02;
    c.border_active = c.border_focus;
    c.danger.fg = pick("#b4130d", "#fc695c");
    c.warning.fg = pick("#6f6100", "#b19809");
    c.success.fg = pick("#2d7046", "#5da973");
    c.info.fg = pick("#00715e", "#92d2ca");
    k.blend_over = Some(c.bg_base);
    k
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn jade_ground_respects_reduced_transparency_and_light_appearance() {
        let jade = kit(true, false);
        assert_eq!(jade.c.bg_base.hex(), "#111c18ff");
        assert_eq!(jade.c.border_focus.hex(), "#92d2caff");
        assert_eq!(jade.c.page, jade.c.bg_base.alpha(GROUND_OPACITY));
        assert_eq!(kit(true, true).c.page, jade.c.bg_base);
        assert_eq!(kit(false, false).c.page.hex(), "#f6f5ddff");
    }
}
