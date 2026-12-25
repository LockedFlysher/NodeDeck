fn main() -> anyhow::Result<()> {
    nodedeck_mesh_daemon::run_from_args(std::env::args_os())
}
