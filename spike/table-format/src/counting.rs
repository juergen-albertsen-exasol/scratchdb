//! Local storage that records which data files were read and how many bytes,
//! to measure pruning on read path (a) (iceberg's `ArrowReader` via `FileIO`).
//! Also shows where a byte cache could sit on that path: a `Storage` layer.

use std::collections::BTreeMap;
use std::ops::Range;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use futures::stream::BoxStream;
use iceberg::Result;
use iceberg::io::{
    FileMetadata, FileRead, FileWrite, InputFile, LocalFsStorage, OutputFile, Storage,
    StorageConfig, StorageFactory,
};
use serde::{Deserialize, Serialize};

/// Bytes read per data file path. Clones share the record.
pub type Reads = Arc<Mutex<BTreeMap<String, u64>>>;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CountingStorageFactory {
    #[serde(skip)]
    pub reads: Reads,
}

impl CountingStorageFactory {
    /// Bytes read per file since the last call; resets the record.
    pub fn take(&self) -> BTreeMap<String, u64> {
        std::mem::take(&mut *self.reads.lock().unwrap())
    }
}

#[typetag::serde]
impl StorageFactory for CountingStorageFactory {
    fn build(&self, _config: &StorageConfig) -> Result<Arc<dyn Storage>> {
        Ok(Arc::new(CountingStorage { reads: self.reads.clone() }))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CountingStorage {
    #[serde(skip)]
    reads: Reads,
}

#[async_trait]
#[typetag::serde]
impl Storage for CountingStorage {
    async fn exists(&self, path: &str) -> Result<bool> {
        LocalFsStorage::new().exists(path).await
    }
    async fn metadata(&self, path: &str) -> Result<FileMetadata> {
        LocalFsStorage::new().metadata(path).await
    }
    async fn read(&self, path: &str) -> Result<Bytes> {
        LocalFsStorage::new().read(path).await
    }
    async fn reader(&self, path: &str) -> Result<Box<dyn FileRead>> {
        Ok(Box::new(CountingRead {
            inner: LocalFsStorage::new().reader(path).await?,
            path: path.to_string(),
            reads: self.reads.clone(),
        }))
    }
    async fn write(&self, path: &str, bytes: Bytes) -> Result<()> {
        LocalFsStorage::new().write(path, bytes).await
    }
    async fn writer(&self, path: &str) -> Result<Box<dyn FileWrite>> {
        LocalFsStorage::new().writer(path).await
    }
    async fn delete(&self, path: &str) -> Result<()> {
        LocalFsStorage::new().delete(path).await
    }
    async fn delete_prefix(&self, path: &str) -> Result<()> {
        LocalFsStorage::new().delete_prefix(path).await
    }
    async fn delete_stream(&self, paths: BoxStream<'static, String>) -> Result<()> {
        LocalFsStorage::new().delete_stream(paths).await
    }
    fn new_input(&self, path: &str) -> Result<InputFile> {
        Ok(InputFile::new(Arc::new(self.clone()), path.to_string()))
    }
    fn new_output(&self, path: &str) -> Result<OutputFile> {
        Ok(OutputFile::new(Arc::new(self.clone()), path.to_string()))
    }
}

struct CountingRead {
    inner: Box<dyn FileRead>,
    path: String,
    reads: Reads,
}

#[async_trait]
impl FileRead for CountingRead {
    async fn read(&self, range: Range<u64>) -> Result<Bytes> {
        if std::env::var_os("SPIKE_TRACE").is_some() {
            eprintln!("read {}..{} ({} bytes)", range.start, range.end, range.end - range.start);
        }
        let bytes = self.inner.read(range).await?;
        *self.reads.lock().unwrap().entry(self.path.clone()).or_default() += bytes.len() as u64;
        Ok(bytes)
    }
}
