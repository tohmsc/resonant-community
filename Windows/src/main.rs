#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::path::PathBuf;
use std::process::ExitCode;

use anyhow::Context;
use serde_json::json;
use tracing_subscriber::EnvFilter;

use resonant::api::mcp_server::MCPServer;
use resonant::app_state::AppState;
use resonant::e2e_tour::run_visual_tour;
use resonant::paths::AppPaths;
use resonant::settings::SettingsManager;
use resonant::win32::single_instance::{notify_existing_instance, SingleInstanceGuard};

fn init_logging() {
    use tracing_subscriber::util::SubscriberInitExt;
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    let _ = resonant::diagnostics::build_process_log_subscriber(filter).try_init();
}

fn main() -> ExitCode {
    init_logging();

    let args: Vec<String> = std::env::args().collect();

    let open_url_arg: Option<String> = args
        .iter()
        .position(|a| a == "--open-url")
        .and_then(|i| args.get(i + 1))
        .cloned()
        .or_else(|| {
            args.iter()
                .skip(1)
                .find(|a| {
                    let lower = a.to_ascii_lowercase();
                    lower.starts_with("resonant://") || lower.starts_with("resonantmac://")
                })
                .cloned()
        });

    if args.iter().any(|a| a == "--mcp") {
        return match run_mcp_mode() {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                eprintln!("MCP server error: {err}");
                ExitCode::from(1)
            }
        };
    }

    if let Some(pos) = args.iter().position(|a| a == "--transcribe-file") {
        let Some(wav_raw) = args.get(pos + 1) else {
            eprintln!("Usage: resonant --transcribe-file <wav-path> [--model <id>] [--download-if-missing] [--save]");
            return ExitCode::from(2);
        };
        let model_id = args
            .iter()
            .position(|a| a == "--model")
            .and_then(|i| args.get(i + 1))
            .map(String::as_str);
        let download_if_missing = args.iter().any(|a| a == "--download-if-missing");
        let save = args.iter().any(|a| a == "--save");

        return match run_transcribe_cli(PathBuf::from(wav_raw), model_id, download_if_missing, save) {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                eprintln!("Transcription failed: {err}");
                ExitCode::from(1)
            }
        };
    }

    if let Some(pos) = args.iter().position(|a| a == "--e2e-visual-tour") {
        let Some(out_raw) = args.get(pos + 1) else {
            eprintln!("Usage: resonant --e2e-visual-tour <output-dir>");
            return ExitCode::from(2);
        };
        return match run_visual_tour_cli(PathBuf::from(out_raw)) {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                eprintln!("Visual tour failed: {err}");
                ExitCode::from(1)
            }
        };
    }

    match run_gui(open_url_arg) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("Resonant exited with error: {err}");
            resonant::win32::window_chrome::show_fatal_error_dialog(
                "Resonant failed to start",
                &format!(
                    "Resonant could not start.\n\n{err}\n\nMake sure the Microsoft Edge WebView2 Runtime is installed."
                ),
            );
            ExitCode::from(1)
        }
    }
}

fn run_mcp_mode() -> anyhow::Result<()> {
    let paths = AppPaths::resolve().context("resolve Resonant paths for MCP")?;
    let settings = SettingsManager::load(paths.clone())?;
    let hipaa = settings.snapshot().hipaa_mode;
    let settings_file = paths.settings_file();
    let server = MCPServer::with_settings_path(
        paths.db_path,
        paths.archive_dir,
        Some(settings_file),
        hipaa,
    );
    server.run_stdio()
}

fn run_transcribe_cli(
    wav_path: PathBuf,
    model_id: Option<&str>,
    download_if_missing: bool,
    save: bool,
) -> anyhow::Result<()> {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .context("create Tokio runtime")?;
    let paths = AppPaths::resolve().context("resolve Resonant paths")?;
    let state = AppState::new(paths, rt.handle().clone())?;
    let report = state.transcribe_wav_file_cli(&wav_path, model_id, download_if_missing, save)?;
    println!("{}", serde_json::to_string_pretty(&json!(report))?);
    Ok(())
}

fn run_visual_tour_cli(out_dir: PathBuf) -> anyhow::Result<()> {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .context("create Tokio runtime")?;
    run_visual_tour(&out_dir, rt.handle().clone())
}

fn run_gui(open_url: Option<String>) -> anyhow::Result<()> {
    let _instance_guard =
        match SingleInstanceGuard::acquire("Local\\ResonantWindowsSingleInstance") {
            Ok(guard) => guard,
            Err(err) => {
                tracing::warn!(error = %err, "Single-instance mutex check failed; continuing");
                return run_gui_inner(open_url);
            }
        };
    if !_instance_guard.is_primary() {
        if let Some(ref raw_url) = open_url {
            if let Ok(paths) = AppPaths::resolve() {
                let _ = resonant::commands::pairing::forward_deeplink_to_running_instance(
                    &paths.user_dir,
                    raw_url,
                );
            }
        }
        notify_existing_instance("Resonant");
        return Ok(());
    }
    run_gui_inner(open_url)
}

fn run_gui_inner(open_url: Option<String>) -> anyhow::Result<()> {
    resonant::win32::shell::ensure_resonant_protocol_registered();
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .context("create Tokio runtime")?;
    let paths = AppPaths::resolve().context("resolve Resonant paths")?;
    let state = AppState::new(paths, rt.handle().clone())?;
    if let Some(raw_url) = open_url {
        state.handle_incoming_url(&raw_url);
    }
    resonant::ui::windows::run_gui_app(state, None)
}
