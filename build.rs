fn main() {
    println!("cargo:rerun-if-changed=docs/app.ico");
    println!("cargo:rerun-if-changed=app.manifest");
    let mut res = winresource::WindowsResource::new();
    if std::env::var("CARGO_CFG_TARGET_ENV").unwrap() == "gnu" {
        res.set_windres_path("windres").set_ar_path("ar");
    }
    res.set_icon("docs/app.ico")
        .set("ProductName", "SMS to Email")
        .set("FileDescription", "SMS to Email")
        .set_manifest_file("app.manifest")
        .compile()
        .expect("Windows resources");
}
