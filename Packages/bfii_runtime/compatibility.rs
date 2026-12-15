// KYBER compatibility build selected by ArmchairDevelopers/Kyber #117 (GPLv3).
use anyhow::{ensure, Context, Result};
use maxima::content::{downloader::ZipDownloader, ContentService};
use maxima::core::{launch::LaunchMode, LockedMaxima};
use maxima::util::hash::hash_file_crc32;
use ring::digest::{Context as Digest, SHA256};
use std::io::Read;
use std::path::{Path, PathBuf};

const EXPECTED_SHA256: &str = "7880e40d79e981b064baaf06f10785601222c6e227a656b70112c24b1f82e2ce";

fn matches_build(path: &Path) -> Result<bool> {
    let mut file = std::fs::File::open(path)?;
    let mut hash = Digest::new(&SHA256);
    let mut buffer = [0u8; 65536];
    loop {
        let count = file.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        hash.update(&buffer[..count]);
    }
    let digest: String = hash
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    Ok(digest == EXPECTED_SHA256)
}

const SWBF2_BUILD_ID: &str = "/shift/star_wars_battlefront/wshotfix/patch__ww_retail_denuvo/wshotfixpcpatch__ww_retail_denuvoproduction_4__win32_patch_retail_5404507718212_42952df2ca746424dae08508a9363ee16.zip";
const _: () = {
    let id = SWBF2_BUILD_ID.as_bytes();
    let mut i = 0;
    while i < id.len() {
        assert!(
            id[i].is_ascii_graphic(),
            "EA build ID must not contain whitespace"
        );
        i += 1;
    }
};
const EXE: &str = "starwarsbattlefrontii.exe";

pub async fn executable(
    maxima: &LockedMaxima,
    slug: &str,
    mode: &LaunchMode,
    selected: Option<String>,
) -> Result<Option<String>> {
    if slug != "star-wars-battlefront-2" || !cfg!(windows) {
        return Ok(selected);
    }
    let LaunchMode::Online(offer) = mode else {
        anyhow::bail!("Sign in with the EA account that owns Battlefront II.");
    };
    let (content, original) = {
        let mut mx = maxima.lock().await;
        let path = match selected {
            Some(path) => PathBuf::from(path),
            None => {
                mx.mut_library()
                    .game_by_base_slug(slug)
                    .await
                    .map_err(|e| anyhow::anyhow!("{e}"))?
                    .context("Battlefront II not found")?
                    .execute_path(false)
                    .await?
            }
        };
        (ContentService::new(mx.auth_storage().clone()), path)
    };
    ensure!(
        original.is_file(),
        "Missing BFII installation: {}",
        original.display()
    );
    let root = original.parent().context("Invalid BFII path")?;
    let target = root.join("kyber_starwarsbattlefrontii.exe");
    log::info!("Checking KYBER compatibility build...");
    let selected_target = target.to_str().context("Invalid game path")?.to_owned();
    if target.is_file() && matches_build(&target)? {
        log::info!("Verified local KYBER compatibility build");
        return Ok(Some(selected_target));
    }
    let url = content
        .download_url(offer, Some(SWBF2_BUILD_ID))
        .await?
        .url()
        .to_owned();
    let stage = tempfile::Builder::new()
        .prefix(".kyber-")
        .tempdir_in(root)
        .context("BFII directory is not writable. Select a writable game library.")?;
    let zip = ZipDownloader::new(offer, &url, stage.path().to_owned())
        .await
        .map_err(|_| {
            anyhow::anyhow!(
                "EA downloadUrl: cannot read game manifest; check network and certificate trust."
            )
        })?;
    let entry = zip
        .manifest()
        .entries()
        .iter()
        .find(|e| e.name().as_str() == EXE)
        .context("Missing BFII compatibility executable in EA manifest")?;
    {
        log::info!("Installing KYBER compatibility build...");
        zip.download_single_file(entry, None).await.map_err(|_| {
            anyhow::anyhow!("EA downloadUrl: failed to retrieve compatibility file.")
        })?;
        let file = stage.path().join(EXE);
        ensure!(
            hash_file_crc32(&file)? == *entry.crc32(),
            "BFII compatibility build CRC mismatch"
        );
        ensure!(
            matches_build(&file)?,
            "Unexpected BFII compatibility build SHA-256"
        );
        tokio::fs::rename(file, &target).await?;
    }
    Ok(Some(selected_target))
}
