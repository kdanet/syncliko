//! What a Linux desktop session adds to the service: its clipboard and its notifications.
#![cfg(target_os = "linux")]

pub mod board;
mod data_control;
pub mod keys;
pub mod notify;
pub mod sleep;
pub mod tray;
mod x11;

pub use board::{Board, Copied, Put};
