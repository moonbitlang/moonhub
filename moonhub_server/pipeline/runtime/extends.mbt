// Preserve the public methods previously promoted implicitly from traits.

///|
pub extend Provider with @debug.Debug::{to_repr}

///|
pub extend ProviderScope with Eq::{not_equal, equal}

///|
pub extend ProviderScope with @debug.Debug::{to_repr}

///|
pub extend QueueReason with Eq::{not_equal, equal}

///|
pub extend QueueReason with @debug.Debug::{to_repr}

///|
