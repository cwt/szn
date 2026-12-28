%global debug_package %{nil}

Name:           szn
Version:        0.14.4
Release:        1%{?dist}
Summary:        Modern terminal multiplexer rewritten in Zig

License:        MIT
URL:            https://github.com/cwt/szn
Source0:        %{url}/archive/refs/tags/v%{version}.tar.gz#/%{name}-%{version}.tar.gz

BuildRequires:  zig >= 0.16.0
BuildRequires:  zig-rpm-macros

Recommends:     libthai

# Compile in ReleaseFast mode for optimal multiplexer throughput
%global _zig_release_mode fast

# Target CPU microarchitecture level per distro and arch:
# - On x86_64: EL10 uses x86_64_v3; Fedora and EL9 use x86_64_v2
# - On other architectures (aarch64, riscv64, etc.): use baseline
%ifarch x86_64
%if 0%{?rhel} >= 10
%global _zig_cpu x86_64_v3
%else
%global _zig_cpu x86_64_v2
%endif
%else
%global _zig_cpu baseline
%endif

%description
szn is a modern terminal multiplexer inspired by tmux, rewritten from scratch
in Zig. It assumes a modern terminal baseline (xterm-256color or newer),
providing UTF-8 box-drawing, SGR mouse tracking, kitty extended keys,
and true-color support out of the box with zero legacy terminal overhead.

%prep
%autosetup -p1
%zig_prep

%build
%zig_build -Dpie=true

%install
%zig_install

%check
# Isolate runtime directory so unit tests do not collide with running sessions
XDG_RUNTIME_DIR=$(mktemp -d) %zig_test

%files
%license LICENSE
%doc README.md
%{_bindir}/szn

%changelog
* Mon Dec 28 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.14.4-1
- Release v0.14.4: multi-line command output from command-prompt (show-options, list-keys, show-messages) now opens a read-only scrollable view with q/Escape dismissal instead of being truncated into the status line (#644); status messages are sanitized and width-clamped so raw LF/ESC can no longer produce staircase output or permanent screen corruption (#645)

* Mon Dec 14 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.14.3-1
- Release v0.14.3: in-place Screen.init/Pane.init eliminating the dangling grid eviction context (#636) and restoreSavedGrid eviction rebind (#637); full closed-bug re-audit residuals — Grid.scrollUp OOM leak/premature evict notify (#638), catch{} logging restoration (#639), CmdEntry dispatch exception documented (#640); detach write loop (#641), AutoHashMapUnmanaged conversion (#642), layout depth cap (#643)

* Mon Dec 14 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.14.2-1
- Release v0.14.2: initialize Window in-place to eliminate dangling stack pointers in Window.init (fixes Fedora 45 Copr %check failure on v0.14.1) and make inline string setters alias-safe (#635)

* Sun Dec 13 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.14.1-1
- Release v0.14.1: tmux-parity status-bar window-list overflow scrolling (< / > markers, active-tab focus, clipped click ranges) and OSC 0/2 pane_title vs ESC k window_name separation (#634)

* Thu Dec 10 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.14.0-1
- Release v0.14.0: 53-bug deep-audit sweep (#581-#633) — localtime_r stack-smash fix, server-freeze write loop, fd-recycle regression, format conditional/regex parity, sixel anchor correctness, Thai cluster table, gate-independent config error surfacing
* Thu Dec 03 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.13.1-1
- Release v0.13.1: raw Linux termios ioctls in compat.zig (fixes glibc stack overflow on riscv64 Release builds), TCSA validation, and compat unit tests

* Fri Nov 27 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.13.0-1
- Release v0.13.0: OSC 8 hyperlinks with click-to-open, Zig 0.17 termios fix, and bug fixes #568-#579

* Mon Nov 23 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.12.0-1
- Release v0.12.0: 5-phase algorithmic performance overhaul, mouse drag-to-resize panes, 10ms escape-time, and bug fixes #563-#567

* Mon Nov 09 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.11.1-1
- Release v0.11.1: mouse drag-to-resize panes, 10ms default escape-time, and title preservation

* Fri Oct 30 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.11.0-1
- Release v0.11.0: dual Zig 0.16/0.17 toolchain support, memory lifecycle reclamation, Lao reflow, and 61-bug stability sweep

* Fri Oct 09 2026 Szn Maintainers <cwt@users.noreply.github.com> - 0.10.0-1
- Initial RPM package release for Fedora and Enterprise Linux
