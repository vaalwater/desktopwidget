//! 打印不同太阳高度下的调色结果，用来核对"天色跟时间走"是否合理。
//! `cargo run -p da-types --example palette`
use da_types::{EnvironmentState, PrecipKind, WorldDescriptor};

fn main() {
    for alt in [40.0f32, 10.0, 2.0, -3.0, -8.0, -30.0] {
        let mut env = EnvironmentState::default();
        env.precip_kind = PrecipKind::None;
        env.sun_altitude = alt;
        env.daylight = ((alt + 6.0) / 18.0).clamp(0.0, 1.0);
        let w = WorldDescriptor::from_env(&env, 0.0);
        println!(
            "alt {alt:>6.1}  day {:.2}  top {:?}  bottom {:?}  glow {:?}",
            w.daylight, w.sky_top, w.sky_bottom, w.horizon_glow
        );
    }
}
