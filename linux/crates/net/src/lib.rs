//! Everything a Syncliko device does on the network: TLS, comparing statements, pairing, connections, clips and files.
//! A front-end talks to it through [`Node`]: commands in, [`Event`]s out.

mod conn;
mod discovery;
mod files;
mod node;
mod pair;
pub mod store;
pub mod sys;
pub mod tls;

pub use files::{FileState, Transfer, new_id};
pub use node::{Clip, Config, Device, Event, Link, Mode, Node, Status};
pub use pair::{Joining, PairError};
