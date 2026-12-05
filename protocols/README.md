# Wayland protocol XML

`wayland.xml` is copied verbatim from Wayland 1.24.0, with its license in the
file. It keeps code generation reproducible while PaperToy's pinned Zig
scanner cannot generate bindings from the Wayland 1.26 core XML. This only
pins the protocol description used by the generator; the renderer links
against the Wayland libraries in `flake.lock`.
