# LACT PPA

Ubuntu PPA packaging for [LACT](https://github.com/ilya-zlobintsev/LACT).

| PPA | Builds |
|---|---|
| [ppa:lact/lact](https://launchpad.net/~lact/+archive/ubuntu/lact) | Releases |
| [ppa:lact/lact-git](https://launchpad.net/~lact/+archive/ubuntu/lact-git) | `master` snapshots |

```sh
sudo add-apt-repository ppa:lact/lact
sudo apt install lact
sudo systemctl enable --now lactd
```

For LACT bugs, use the [upstream issue tracker](https://github.com/ilya-zlobintsev/LACT/issues). Open issues here for packaging problems only.
