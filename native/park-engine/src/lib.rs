//! Stateless, allocation-free domain rules. Only `bridge` knows about C pointers.
mod bridge;
pub mod library;
pub mod media;
pub mod reader;
pub mod strip;
