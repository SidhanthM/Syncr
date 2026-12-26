//! Layout policy shared by the Mac and the phone. Pure functions over explicit inputs: the
//! platforms measure (text lines, card heights) and draw; the rules live here once.
//! Sizes written in points are canvas units here, three to a point.
mod aside;
#[cfg(test)]
mod aside_tests;
mod flip;
#[cfg(test)]
mod flip_tests;
mod handle;
#[cfg(test)]
mod handle_tests;
mod ink;
#[cfg(test)]
mod ink_tests;
mod margin;
#[cfg(test)]
mod margin_tests;
mod pages;
#[cfg(test)]
mod pages_tests;
mod spot;
#[cfg(test)]
mod spot_tests;

pub use aside::*;
pub use flip::*;
pub use handle::*;
pub use ink::*;
pub use margin::*;
pub use pages::*;
pub use spot::*;

const PT: f32 = 3.0;
