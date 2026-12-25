fn main() {
    let code = nodedeck_engine::ctl::run_from_args(std::env::args_os());
    if code != 0 {
        std::process::exit(code);
    }
}
