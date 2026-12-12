bcachefs_tools_install:
  pkg.installed:
    - name: bcachefs-tools
    - refresh: True

{% if not salt['environ.get']('DPKG_MAINTSCRIPT_PACKAGE', '') %}

{% set config = salt['omv_conf.get']('conf.service.bcachefs') %}
{% set channel = 'snapshot' if config.suite == 'bcachefs-tools-snapshot' else 'release' %}
{% set build = 'container' if config.get('modulebuild', 'dkms') == 'container' else 'dkms' %}

# Read by omv-bcachefs-module, including from the kernel hooks, which run
# outside salt.
bcachefs_module_defaults:
  file.managed:
    - name: /etc/default/omv-bcachefs
    - contents: |
        # Managed by openmediavault-bcachefs. Changes are overwritten.
        BCACHEFS_MODULE_CHANNEL={{ channel }}
        BCACHEFS_MODULE_BUILD={{ build }}
    - user: root
    - group: root
    - mode: '0644'

{% if build == 'container' %}
# Container mode: the module is built in a Docker or Podman container that
# carries the Rust toolchain, so DKMS must not also provide one (and a
# bcachefs-kernel-dkms whose build fails breaks every kernel install).
bcachefs_kernel_dkms_remove:
  pkg.purged:
    - name: bcachefs-kernel-dkms

# The build needs the running kernel's headers, and the headers metapackage
# so later kernels get theirs (the header_postinst.d hook then builds).
bcachefs_kernel_headers:
  cmd.run:
    - name: |
        set -e
        kver=$(uname -r)
        pkgs=""
        if dpkg-query -W -f='${Status}' proxmox-default-kernel 2>/dev/null | grep -q 'ok installed'; then
          pkgs="proxmox-default-headers"
          [ -e "/lib/modules/$kver/build/Makefile" ] || pkgs="$pkgs proxmox-headers-$kver"
        else
          arch=$(dpkg --print-architecture)
          if dpkg-query -W -f='${Status}' "linux-image-$arch" 2>/dev/null | grep -q 'ok installed'; then
            pkgs="linux-headers-$arch"
          fi
          [ -e "/lib/modules/$kver/build/Makefile" ] || pkgs="$pkgs linux-headers-$kver"
        fi
        [ -n "$pkgs" ] || exit 0
        # shellcheck disable=SC2086
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $pkgs
    - require:
      - pkg: bcachefs_tools_install

# Docker (e.g. from openmediavault-compose) is used when present; otherwise
# install Debian's Podman, which needs no daemon.
bcachefs_container_engine:
  pkg.installed:
    - name: podman
    - unless: 'command -v docker >/dev/null 2>&1 || command -v podman >/dev/null 2>&1'
{% else %}
# Back from container mode: drop container-built modules so DKMS (whose
# install below is skipped while an updates/bcachefs.ko exists) takes over.
bcachefs_container_modules_remove:
  cmd.run:
    - name: |
        for m in /lib/modules/*/updates/.bcachefs-prebuilt-version; do
          [ -f "$m" ] && grep -q '^container:' "$m" || continue
          d=$(dirname "$m"); k=$(basename "$(dirname "$d")")
          rm -f "$d/bcachefs.ko" "$m"
          depmod -a "$k" || true
        done
    - onlyif: grep -qs '^container:' /lib/modules/*/updates/.bcachefs-prebuilt-version
{% endif %}

# bcachefs is no longer maintained in mainline, so we never use an in-tree
# module. Try to install a prebuilt module matching the running kernel from
# module.bcachefs.org (Debian amd64/arm64 kernels; .ko or .ko.xz; no local
# build). The helper exits non-zero when no matching module exists, so
# "|| true" keeps the state green and lets the DKMS fallback below take over.
# In container mode the helper builds the module itself when no prebuilt one
# matches; the first run also builds the toolchain image, which takes a few
# minutes.
bcachefs_module_prebuilt:
  cmd.run:
    - name: omv-bcachefs-module install || true
    - env:
      - BCACHEFS_MODULE_CHANNEL: {{ channel }}
      - BCACHEFS_MODULE_BUILD: {{ build }}
    - require:
      - pkg: bcachefs_tools_install
      - file: bcachefs_module_defaults
{% if build == 'container' %}
      - pkg: bcachefs_kernel_dkms_remove
      - cmd: bcachefs_kernel_headers
      - pkg: bcachefs_container_engine
{% else %}
      - cmd: bcachefs_container_modules_remove
{% endif %}

# Fallback for the Proxmox kernel and any kernel without a prebuilt module:
# build it locally with DKMS. Since bcachefs-tools 1.40 the module is Rust:
# the build needs the matching kernel headers, rustc >= 1.89, the matching
# rust-src and bindgen. The package only pulls in Debian's rustc (1.85 on
# trixie), so a DKMS build can fail on toolchain grounds; the settings page
# reports the reason.
{% if build == 'dkms' %}
bcachefs_kernel_dkms_install:
  pkg.installed:
    - name: bcachefs-kernel-dkms
    - unless: 'test -f /lib/modules/$(uname -r)/updates/bcachefs.ko'
    - require:
      - cmd: bcachefs_module_prebuilt
{% endif %}

bcachefs_kmod_load:
  cmd.run:
    - name: modprobe --quiet bcachefs || true
    - unless: lsmod | grep -q '^bcachefs '
    - require:
      - cmd: bcachefs_module_prebuilt
{% if build == 'dkms' %}
      - pkg: bcachefs_kernel_dkms_install
{% endif %}

# Generic build verification: confirm a usable module actually exists for the
# running kernel after provisioning. Fails loudly (visible in Apply Changes)
# instead of silently leaving a broken state if the prebuilt fetch and the DKMS
# build both produced nothing (usually missing headers or a Rust toolchain
# older than the module needs).
bcachefs_module_verify:
  cmd.run:
    - name: |
        if modinfo -k "$(uname -r)" bcachefs >/dev/null 2>&1; then
          echo "bcachefs: kernel module present for $(uname -r)"
        else
          echo "bcachefs: ERROR - no kernel module available for $(uname -r) after provisioning." >&2
{% if build == 'container' %}
          echo "Inspect the container build log: /var/lib/omv-bcachefs/build/$(uname -r).log" >&2
{% else %}
          echo "If DKMS was used, inspect the build log under /var/lib/dkms/bcachefs/*/build/make.log" >&2
{% endif %}
          exit 1
        fi
    - require:
      - cmd: bcachefs_kmod_load

bcachefs_modules_load_conf:
  file.managed:
    - name: /etc/modules-load.d/bcachefs.conf
    - contents: "bcachefs"
    - user: root
    - group: root
    - mode: '0644'

{% endif %}
