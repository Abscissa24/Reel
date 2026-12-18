pkgname=reel
pkgver=0.1.0
pkgrel=1
pkgdesc="A minimal video player for Sleex"
url="https://github.com/Abscissa24/Reel"
arch=('x86_64')
license=('GPL-3.0-only')
depends=('qt6-base' 'qt6-declarative' 'qt6-multimedia' 'qt6-multimedia-ffmpeg' 'qt6-svg' 'ffmpeg' 'hicolor-icon-theme' 'sleex-ui-kit')
makedepends=('cargo')
source=()
sha256sums=()

build() {
    cd "$startdir"
    unset CFLAGS CXXFLAGS LDFLAGS RUSTFLAGS
    CFLAGS=-fno-lto CXXFLAGS=-fno-lto cargo build --release
}

package() {
    cd "$startdir"
    install -Dm755 target/release/reel "$pkgdir/usr/bin/reel"
    install -Dm644 assets/reel.desktop "$pkgdir/usr/share/applications/reel.desktop"
    install -Dm644 assets/reel.svg "$pkgdir/usr/share/icons/hicolor/scalable/apps/reel.svg"
    install -Dm644 LICENSE "$pkgdir/usr/share/licenses/$pkgname/LICENSE"
}
