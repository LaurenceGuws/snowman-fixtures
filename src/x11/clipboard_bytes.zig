//! Only these synthetic clipboard contents are used by the private actors.
/// The maximum payload the fixture will record or serve.
pub const max_bytes = 256;
/// Initially uncached multiline selection.
pub const first =
    "Snowman clipboard fixture\n\n" ++
    "First line of a private test.\n" ++
    "Second line includes spacing:   preserved.\n" ++
    "Third line has a UTF-8 snowman: ☃\n" ++
    "The contents are data, not commands.";
/// A replacement with the same MIME type.
pub const second = "alpha\nbeta\ngamma";
/// A replacement with a different MIME advertisement.
pub const replacement = "different selection ☃\nline two";
/// Selection owned by the real SDL X11 client.
pub const x11_owned = "X11-owned\nclipboard";
