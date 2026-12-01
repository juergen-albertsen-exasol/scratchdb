//! A file-based Iceberg catalog: no service, no database, only files.
//!
//! Layout under the warehouse directory:
//!
//! ```text
//! <warehouse>/<namespace>/<table>/metadata/v<N>.metadata.json
//! <warehouse>/<namespace>/<table>/data/...
//! ```
//!
//! The current metadata of a table is the file with the highest `N`. A commit
//! writes the new metadata to a temporary file and hard-links it to
//! `v<N+1>.metadata.json`; the link fails if that name exists, so of two
//! commits based on the same version exactly one succeeds (on S3 the same
//! rule is a conditional put with `If-None-Match: *`). The loser gets
//! `CatalogCommitConflicts` and can retry on the new version.

use std::collections::HashMap;
use std::io::ErrorKind as IoErrorKind;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use iceberg::io::{FileIO, FileIOBuilder, LocalFsStorageFactory, StorageFactory};
use iceberg::spec::{TableMetadata, TableMetadataBuilder};
use iceberg::table::Table;
use iceberg::{
    Catalog, Runtime, Error, ErrorKind, Namespace, NamespaceIdent, Result, TableCommit, TableCreation,
    TableIdent, TableRequirement, TableUpdate,
};
use uuid::Uuid;

const METADATA_DIR: &str = "metadata";

#[derive(Debug)]
pub struct FileCatalog {
    warehouse: PathBuf,
    file_io: FileIO,
    /// iceberg's handle to the tokio runtimes for I/O and CPU work
    /// (scratchdb would pass its own, e.g. a separate CPU pool).
    runtime: Runtime,
}

impl FileCatalog {
    /// Opens (or creates) a catalog rooted at `warehouse`. Must be called
    /// inside a tokio runtime.
    pub fn new(warehouse: impl Into<PathBuf>) -> Result<Self> {
        Self::with_storage(warehouse, Arc::new(LocalFsStorageFactory))
    }

    /// Like [`FileCatalog::new`] with a custom storage (e.g. one that counts reads).
    pub fn with_storage(
        warehouse: impl Into<PathBuf>,
        storage: Arc<dyn StorageFactory>,
    ) -> Result<Self> {
        let warehouse = warehouse.into();
        std::fs::create_dir_all(&warehouse).map_err(io_err)?;
        Ok(Self {
            warehouse,
            file_io: FileIOBuilder::new(storage).build(),
            runtime: Runtime::try_current()?,
        })
    }

    pub fn file_io(&self) -> &FileIO {
        &self.file_io
    }

    fn namespace_dir(&self, ns: &NamespaceIdent) -> PathBuf {
        ns.iter().fold(self.warehouse.clone(), |p, part| p.join(part))
    }

    fn table_dir(&self, ident: &TableIdent) -> PathBuf {
        self.namespace_dir(ident.namespace()).join(ident.name())
    }

    /// Commits `updates` to a table if `requirements` hold against its
    /// current metadata. This is the single commit path: `update_table`
    /// (used by iceberg's own transactions, e.g. appends from DataFusion
    /// INSERT) and scratchdb's copy-on-write commit both go through it.
    pub async fn commit(
        &self,
        ident: &TableIdent,
        requirements: Vec<TableRequirement>,
        updates: Vec<TableUpdate>,
    ) -> Result<Table> {
        let dir = self.table_dir(ident).join(METADATA_DIR);
        let (version, current) = current_metadata(&dir)?.ok_or_else(|| not_found(ident))?;
        let metadata = TableMetadata::read_from(&self.file_io, path_str(&current)?).await?;
        for requirement in &requirements {
            requirement.check(Some(&metadata)).map_err(|e| {
                Error::new(
                    ErrorKind::CatalogCommitConflicts,
                    format!("table {ident} changed concurrently"),
                )
                .with_source(e)
                .with_retryable(true)
            })?;
        }
        let mut builder = metadata.into_builder(Some(path_str(&current)?.to_string()));
        for update in updates {
            builder = update.apply(builder)?;
        }
        let new_metadata = builder.build()?.metadata;
        let location = publish_metadata(&dir, version + 1, &new_metadata)?;
        self.table(ident.clone(), new_metadata, &location)
    }

    fn table(&self, ident: TableIdent, metadata: TableMetadata, location: &Path) -> Result<Table> {
        Table::builder()
            .identifier(ident)
            .metadata(metadata)
            .metadata_location(path_str(location)?.to_string())
            .file_io(self.file_io.clone())
            .runtime(self.runtime.clone())
            .build()
    }
}

#[async_trait]
impl Catalog for FileCatalog {
    async fn list_namespaces(&self, parent: Option<&NamespaceIdent>) -> Result<Vec<NamespaceIdent>> {
        if parent.is_some() {
            return Ok(vec![]); // one level only in the spike
        }
        let mut out = vec![];
        for entry in std::fs::read_dir(&self.warehouse).map_err(io_err)? {
            let entry = entry.map_err(io_err)?;
            if entry.file_type().map_err(io_err)?.is_dir() {
                out.push(NamespaceIdent::new(entry.file_name().to_string_lossy().into()));
            }
        }
        Ok(out)
    }

    async fn create_namespace(
        &self,
        ns: &NamespaceIdent,
        _properties: HashMap<String, String>,
    ) -> Result<Namespace> {
        let dir = self.namespace_dir(ns);
        match std::fs::create_dir(&dir) {
            Ok(()) => Ok(Namespace::new(ns.clone())),
            Err(e) if e.kind() == IoErrorKind::AlreadyExists => Err(Error::new(
                ErrorKind::NamespaceAlreadyExists,
                format!("namespace {ns:?} exists"),
            )),
            Err(e) => Err(io_err(e)),
        }
    }

    async fn get_namespace(&self, ns: &NamespaceIdent) -> Result<Namespace> {
        if self.namespace_exists(ns).await? {
            Ok(Namespace::new(ns.clone()))
        } else {
            Err(Error::new(ErrorKind::NamespaceNotFound, format!("namespace {ns:?}")))
        }
    }

    async fn namespace_exists(&self, ns: &NamespaceIdent) -> Result<bool> {
        Ok(self.namespace_dir(ns).is_dir())
    }

    async fn update_namespace(
        &self,
        _ns: &NamespaceIdent,
        _properties: HashMap<String, String>,
    ) -> Result<()> {
        Err(unsupported("update_namespace"))
    }

    async fn drop_namespace(&self, ns: &NamespaceIdent) -> Result<()> {
        std::fs::remove_dir(self.namespace_dir(ns)).map_err(io_err)
    }

    async fn list_tables(&self, ns: &NamespaceIdent) -> Result<Vec<TableIdent>> {
        let mut out = vec![];
        for entry in std::fs::read_dir(self.namespace_dir(ns)).map_err(io_err)? {
            let entry = entry.map_err(io_err)?;
            if entry.path().join(METADATA_DIR).is_dir() {
                out.push(TableIdent::new(ns.clone(), entry.file_name().to_string_lossy().into()));
            }
        }
        Ok(out)
    }

    async fn create_table(&self, ns: &NamespaceIdent, creation: TableCreation) -> Result<Table> {
        let ident = TableIdent::new(ns.clone(), creation.name.clone());
        let dir = self.table_dir(&ident);
        let creation = TableCreation {
            location: Some(format!("file://{}", path_str(&dir)?)),
            ..creation
        };
        let metadata = TableMetadataBuilder::from_table_creation(creation)?.build()?.metadata;
        let metadata_dir = dir.join(METADATA_DIR);
        std::fs::create_dir_all(&metadata_dir).map_err(io_err)?;
        let location = publish_metadata(&metadata_dir, 1, &metadata).map_err(|e| {
            if e.kind() == ErrorKind::CatalogCommitConflicts {
                Error::new(ErrorKind::TableAlreadyExists, format!("table {ident} exists"))
            } else {
                e
            }
        })?;
        self.table(ident, metadata, &location)
    }

    async fn load_table(&self, ident: &TableIdent) -> Result<Table> {
        let dir = self.table_dir(ident).join(METADATA_DIR);
        let (_, location) = current_metadata(&dir)?.ok_or_else(|| not_found(ident))?;
        let metadata = TableMetadata::read_from(&self.file_io, path_str(&location)?).await?;
        self.table(ident.clone(), metadata, &location)
    }

    async fn drop_table(&self, ident: &TableIdent) -> Result<()> {
        // Spike: drop and purge are the same.
        std::fs::remove_dir_all(self.table_dir(ident)).map_err(io_err)
    }

    async fn purge_table(&self, ident: &TableIdent) -> Result<()> {
        self.drop_table(ident).await
    }

    async fn table_exists(&self, ident: &TableIdent) -> Result<bool> {
        Ok(current_metadata(&self.table_dir(ident).join(METADATA_DIR))?.is_some())
    }

    async fn rename_table(&self, _src: &TableIdent, _dest: &TableIdent) -> Result<()> {
        Err(unsupported("rename_table"))
    }

    async fn register_table(&self, _ident: &TableIdent, _location: String) -> Result<Table> {
        Err(unsupported("register_table"))
    }

    async fn update_table(&self, mut commit: TableCommit) -> Result<Table> {
        let ident = commit.identifier().clone();
        let requirements = commit.take_requirements();
        let updates = commit.take_updates();
        self.commit(&ident, requirements, updates).await
    }
}

/// The highest `v<N>.metadata.json` in `dir`, if any.
fn current_metadata(dir: &Path) -> Result<Option<(u64, PathBuf)>> {
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == IoErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(io_err(e)),
    };
    let mut best: Option<(u64, PathBuf)> = None;
    for entry in entries {
        let entry = entry.map_err(io_err)?;
        let name = entry.file_name();
        let Some(version) = name
            .to_str()
            .and_then(|n| n.strip_prefix('v'))
            .and_then(|n| n.strip_suffix(".metadata.json"))
            .and_then(|n| n.parse::<u64>().ok())
        else {
            continue;
        };
        if best.as_ref().is_none_or(|(v, _)| version > *v) {
            best = Some((version, entry.path()));
        }
    }
    Ok(best)
}

/// Writes `metadata` as `v<version>.metadata.json`, failing with
/// `CatalogCommitConflicts` if that version exists. The file appears
/// complete or not at all: it is written and synced under a temporary
/// name, then hard-linked (link fails if the target exists).
fn publish_metadata(dir: &Path, version: u64, metadata: &TableMetadata) -> Result<PathBuf> {
    use std::io::Write;
    let json = serde_json::to_vec(metadata).map_err(|e| {
        Error::new(ErrorKind::Unexpected, "cannot serialize table metadata").with_source(e)
    })?;
    let tmp = dir.join(format!(".tmp-{}.metadata.json", Uuid::now_v7()));
    let target = dir.join(format!("v{version}.metadata.json"));
    {
        let mut file = std::fs::File::create_new(&tmp).map_err(io_err)?;
        file.write_all(&json).map_err(io_err)?;
        file.sync_all().map_err(io_err)?;
    }
    let linked = std::fs::hard_link(&tmp, &target);
    let _ = std::fs::remove_file(&tmp);
    match linked {
        Ok(()) => Ok(target),
        Err(e) if e.kind() == IoErrorKind::AlreadyExists => Err(Error::new(
            ErrorKind::CatalogCommitConflicts,
            format!("metadata version {version} was committed concurrently"),
        )
        .with_retryable(true)),
        Err(e) => Err(io_err(e)),
    }
}

fn path_str(p: &Path) -> Result<&str> {
    p.to_str()
        .ok_or_else(|| Error::new(ErrorKind::DataInvalid, format!("non-UTF-8 path {p:?}")))
}

fn io_err(e: std::io::Error) -> Error {
    Error::new(ErrorKind::Unexpected, "file catalog I/O failed").with_source(e)
}

fn not_found(ident: &TableIdent) -> Error {
    Error::new(ErrorKind::TableNotFound, format!("table {ident} not found"))
}

fn unsupported(what: &str) -> Error {
    Error::new(ErrorKind::FeatureUnsupported, format!("{what} is not supported by the spike catalog"))
}
