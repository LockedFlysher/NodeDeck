//! NodeDeck Shared Core (`nodedeck-core`)
//!
//! Single source of truth for all cross-platform business logic across macOS, Linux,
//! Android, and future Windows/iOS clients. Uses pure Rust + `rustls` with zero
//! system OpenSSL/Python/GTK ABI dependencies.

pub mod control_plane;
pub mod host_access;
pub mod mesh;
pub mod models;
pub mod peer_protocol;
pub mod platform;
pub mod room_voice;
pub mod ssh;
pub mod stream_math;
pub mod sunshine;
pub mod updater;
pub mod wol;

pub use control_plane::{ControlPlaneClient, ControlPlaneError};
pub use mesh::{
    build_easytier_runtime_toml, build_easytier_runtime_toml_with_mode,
    build_room_easytier_runtime_toml, derive_collab_pin, discover_lan_ips, expand_seed_uris,
    fetch_live_peer_transports, fetch_live_peer_transports_on_portal, load_routing_mode,
    match_peer_transport, parse_easytier_transports, MeshPeerTransport, MeshRoutingMode,
    TransportKind, ROOM_EASYTIER_RPC_PORTAL, ROOM_VOICE_UDP_PORT,
};
pub use models::*;
pub use ssh::{parse_remote_metrics, parse_ssh_config, upsert_ssh_host, RemoteMetrics, SshHost};
pub use stream_math::{recommended_bitrate_kbps, StreamRefreshRate, StreamResolutionPreset};
pub use sunshine::{
    approve_collab_pin_if_pending, ensure_sunshine_api_creds, parse_host_conf,
    parse_server_info_xml, remove_client_cert_from_state, resolve_state_file_path,
    revoke_collab_clients_live, sync_client_certs_to_state, unpair_all_clients_live,
    unpair_client_by_uuid_live, write_host_conf, COLLAB_CLIENT_NAME_PREFIX, HostConfPatch,
    SunshineServerInfo,
};
pub use wol::{
    build_magic_packet, discover_local_mac_addresses, lookup_arp_mac_for_ips, normalize_mac_list,
    parse_mac, send_wol_magic_packets,
};
