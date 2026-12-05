#!@shell@
# Private compiler, not the wallpaper launcher. No session mounts, devices,
# network, user library, or profile; only the store and fresh pseudo-filesystems.
set -eu
[ "$#" = 1 ] && [ "$1" = --validate-glsl ] || exit 3
exec @bwrap@ --die-with-parent --new-session --unshare-all --clearenv \
  --ro-bind /nix/store /nix/store --proc /proc --dev /dev --tmpfs /tmp --dir /run \
  --chdir / --setenv HOME /tmp --setenv TMPDIR /tmp \
  --setenv __EGL_VENDOR_LIBRARY_FILENAMES @mesaVendor@ \
  --setenv LIBGL_ALWAYS_SOFTWARE 1 --setenv GALLIUM_DRIVER llvmpipe \
  --setenv LP_NUM_THREADS 1 --setenv MESA_SHADER_CACHE_DISABLE true \
  -- @renderer@ --validate-glsl
