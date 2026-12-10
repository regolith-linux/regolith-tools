# regolith-tools

Small Regolith tools that don't need a repository of their own. The
repository is a single Debian source package, `regolith-tools`, that builds
one binary package per tool, so each tool can be installed on its own and
nothing pulls one in by accident.

| Binary package | Installs | Purpose |
| --- | --- | --- |
| `regolith-convert-to-debian` | `/usr/sbin/regolith-convert-to-debian` | Turn a Regolith desktop on Ubuntu 26.04 into a Debian forky system, keeping Regolith |

## regolith-convert-to-debian

Moves a machine running Regolith on Ubuntu 26.04 to Debian forky in one
run, without reinstalling. When it finishes, the package sources point at
Debian and at Regolith's Debian archive, the installed packages are the
Debian builds, and the system identifies itself as Debian everywhere
(`/etc/os-release`, the dpkg vendor origin). Regolith stays installed, now
from its Debian archive.

No other package depends on or recommends this one. Install it only on the
machine you want to convert:

```
sudo apt install regolith-convert-to-debian
```

### Usage

```
sudo regolith-convert-to-debian [options]
```

| Option | Default | Meaning |
| --- | --- | --- |
| `--debian-mirror URL` | `http://deb.debian.org/debian` | Debian archive to switch to |
| `--debian-keyring FILE` | `/usr/share/keyrings/debian-archive-keyring.gpg` | keyring that verifies that archive |
| `--regolith-mirror URL` | `https://archive.regolith-desktop.com` | Regolith archive |
| `--regolith-stage testing\|unstable` | the stage each Regolith source already uses | Regolith stage to follow on Debian |
| `--yes` | | don't ask for confirmation |
| `--dry-run` | | work out and print the changes, change nothing |
| `--resume` | | finish a conversion that stopped partway |

Start with a dry run. It refreshes the package lists, plans the whole
change and prints it, then exits without touching the system:

```
sudo regolith-convert-to-debian --dry-run
```

The report has one line per notable change, in no particular order:

- `replace: <old> -> <new>`: an Ubuntu package whose job a Debian package
  with another name takes over (for example the coreutils variants, the
  generic kernel metapackages, the Ubuntu keyring)
- `remove: <package>`: a package that Debian and Regolith's Debian archive
  don't provide, or that can't be installed there
- `keep: <package>`: a package installed from a third-party archive that
  Debian doesn't provide; it stays as it is
- `disable source: <file>`: a source file whose entries are switched off
- `kept modified conffile: <path>`: an obsolete configuration file that you
  edited, so it stays in place

Run it without `--dry-run` to convert. It asks once before it changes
anything, unless you pass `--yes`.

### What changes

- **Sources.** A new `/etc/apt/sources.list.d/debian.sources` points at the
  Debian mirror, suite `forky`, component `main`, plus `contrib non-free
  non-free-firmware` when the Ubuntu sources had `restricted` or `multiverse`,
  and `deb-src` when they had source entries. Ubuntu entries are switched
  off. Regolith entries keep their file, format, architectures and keyring
  and are pointed at `<regolith-mirror>/debian/<stage>`, suite `testing`,
  component `main`. Third-party entries stay in place but are disabled
  (`Enabled: no` in deb822 files, a `# disabled by
  regolith-convert-to-debian:` comment in one-line files). A copy of the
  original `/etc/apt` is kept under `/var/backups/regolith-convert-to-debian/apt/`.
- **Packages.** Every installed package moves to the version Debian and
  Regolith's Debian archive offer, even when that is a lower version than
  the Ubuntu one. Packages those archives don't offer are removed, except
  ones installed from a third-party archive. Packages that were installed
  only because a removed package needed them are marked as manually
  installed, so `apt autoremove` leaves them alone.
- **Identity.** `/etc/os-release` becomes Debian's, and
  `/etc/dpkg/origins/default` points at `debian`. Obsolete configuration
  files are deleted unless you edited them.

### Before it starts

The tool checks the system first and refuses, changing nothing, when:

- it isn't run as root;
- the system isn't Ubuntu 26.04, or is already Debian;
- a package is on hold (release holds with `apt-mark unhold`);
- a package is half-installed or broken (fix with `dpkg --configure -a`);
- standard input isn't a terminal and `--yes` wasn't given;
- the default Debian keyring is missing and `--debian-keyring` wasn't given
  (install `debian-archive-keyring`, or pass a keyring file);
- a Regolith source uses a stage other than `testing` or `unstable` and
  `--regolith-stage` wasn't given.

### Exit status

| Status | Meaning |
| --- | --- |
| 0 | converted, or dry run finished |
| 2 | refused or usage error; nothing changed |
| 3 | failed before any package changed (for example the mirror can't be read, a signature doesn't match the keyring, or a package can't be downloaded); everything was put back |
| 4 | failed while packages were changing; run `sudo regolith-convert-to-debian --resume --yes` with the same mirror options to finish |

### Not covered

The tool converts Ubuntu 26.04 to Debian forky on amd64 only. It doesn't
deal with the boot loader, Snap packages, desktop session settings, network
or cloud configuration, or other releases and suites. Check that the
machine still boots the Debian kernel before you rely on it.

## Building and testing

```
sudo apt build-dep .
dpkg-buildpackage -b -us -uc
```

The autopkgtests in `debian/tests/` never convert the machine they run on:
they build a small Ubuntu-like root in a temporary directory, with local
signed archives, and run the tool inside it with `chroot`. Run them as root
after installing the package:

```
sudo autopkgtest --no-built-binaries . -- null
```

## License

The tools are under the MIT license (see [LICENSE](LICENSE)); the Debian
packaging in `debian/` is under GPL-3.0 or later. See `debian/copyright`.
