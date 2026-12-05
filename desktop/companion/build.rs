fn main() {
    println!("cargo:rerun-if-env-changed=PAPERTOY_RUNE_RUNPATH");
    if let Ok(path) = std::env::var("PAPERTOY_RUNE_RUNPATH") {
        println!("cargo:rustc-link-arg=-Wl,-rpath,{path}");
    }
}
