# LACT packages for Ubuntu and Linux Mint

| PPA | Contents |
|---|---|
| [ppa:lact/lact](https://launchpad.net/~lact/+archive/ubuntu/lact) | releases |
| [ppa:lact/lact-git](https://launchpad.net/~lact/+archive/ubuntu/lact-git) | latest commit of master |

```sh
sudo add-apt-repository ppa:lact/lact
sudo apt install lact
sudo systemctl enable --now lactd
```

Both PPAs contain the same `lact` package. Git versions look like `0.10.2+git202701011523.3571bb8`:
higher than the latest release, lower than the next one.

## How it works

The [upload workflow](.github/workflows/upload.yml) runs daily. If there is a new LACT release or commit,
it uploads one source package per Ubuntu release, and Launchpad builds them.
It can also be started manually. It needs the secrets `GPG_KEY` and `GPG_PASSPHRASE`, a key of a member of the
[Launchpad team](https://launchpad.net/~lact).

The packaging follows the [Copr spec](https://github.com/ilya-zlobintsev/LACT/blob/master/pkg/fedora-spec/lact.spec):
the source tarball is built with the distro's Rust and installed with `make install`.
Launchpad builds have no network access, so the Rust dependencies are uploaded as a second tarball.

## Maintenance

- Packaging fix for a release that is already uploaded: start the workflow with a higher revision
- New Ubuntu release: add it to `SERIES` in `build-source.sh`
- LACT needs a newer Rust: change `1.97` in `debian/control` and `debian/rules`.
  The version has to be available in [all supported Ubuntu releases](https://packages.ubuntu.com/search?keywords=rustc-1&searchon=names)
- Changed dependencies: compare `debian/control` with the Copr spec
