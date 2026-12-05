//! Claude.app's host tools, host instructions and the visualize server are extracted from the
//! installed Claude.app into `assets/` (tools/re/update.sh) and embedded in the binary. They are
//! Anthropic's text, so a public checkout does not carry them: without them the daemon still
//! builds and runs, it just serves no Claude.app host tools until `tools/re/update.sh` has run.
use std::path::Path;

fn main() {
    let out = std::env::var("OUT_DIR").unwrap();
    let mut all = true;
    for name in ["host_tools.json", "host_prompt.json", "visualize.json"] {
        let src = Path::new("assets").join(name);
        println!("cargo:rerun-if-changed={}", src.display());
        let text = std::fs::read_to_string(&src).unwrap_or_else(|_| {
            all = false;
            println!("cargo:warning=assets/{name} is missing (run tools/re/update.sh with Claude.app installed); building without it");
            "{}".to_string()
        });
        std::fs::write(Path::new(&out).join(name), text).unwrap();
    }
    println!("cargo:rerun-if-changed=assets");
    // Tests of the extracted content run only when it was there to embed.
    println!("cargo:rustc-env=CLUST_CLAUDE_APP_ASSETS={}", if all { "1" } else { "0" });
}
