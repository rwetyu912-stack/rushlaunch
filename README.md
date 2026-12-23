# rushlaunch

> **Status: Pre-alpha** — masih tahap pengembangan awal, fitur dan perilaku bisa berubah.

Launcher Wayland native (layer-shell) buat MangoWM/Niri dan compositor wlroots lain.
Dibuat pakai Zig + Cairo/Pango + librsvg, tanpa GTK, dengan kategori aplikasi dan fuzzy search instan.

## Fitur

- **Native Wayland layer-shell** — overlay `zwlr_layer_shell_v1`, keyboard exclusive, pointer (hover, klik, scroll), tanpa window manager biasa.
- **Kategori aplikasi** — Semua, Favorit, Dev, Grafis, Internet, Media, Kantor, Game, Sistem, Utilitas, Edukasi, Atur.
  Kategori yang kosong otomatis disembunyikan. Mapping satu grup utama per aplikasi berdasarkan `Categories` di `.desktop`.
- **Fuzzy search cepat** — multi-kata (AND), ranking berbasis word-boundary/prefix/substring, bobot nama > keywords > generic > komentar > id > kategori, bonus favorit + frekuensi pemakaian, highlight huruf yang match di nama.
- **Tanpa delay** — semua hasil dihitung ulang sinkron tiap ketikan (puluhan mikrodetik untuk ~10–100 app), tanpa polling/animasi idle, zero write ke stdout/stderr saat normal.
- **Ikon** — lazy-load SVG/PNG dari Papirus/hicolor/Adwaita/breeze dan `/usr/share/pixmaps`, fallback glyph kategori kalau ikon tidak ketemu.
- **Persisten** — favorit (`~/.config/rushlaunch/favorites`) dan usage (`~/.cache/rushlaunch/usage.tsv`).
- **Tema otomatis** — baca `~/.config/fuzzel/fuzzel.ini` dulu (biar warnanya sinkron sama fuzzel), lalu override lewat `~/.config/rushlaunch/config.ini`.
- **Launch** — parse `Exec` (quote + field code `%f/%F/%u/%U/%c/%k/%i/dll`), `Terminal=true` dibungkus `foot -e {cmd}`, `Path` sebagai working directory, `fork`+`setsid` jadi launcher langsung keluar setelah aplikasi di-spawn.

## Keybind

| Tombol | Aksi |
|---|---|
| Ketik | Cari aplikasi (UTF-8) |
| `Up`/`Down`, `Ctrl+P`/`Ctrl+N` | Navigasi pilihan |
| `PageUp`/`PageDown` | Lompat 1 layar |
| `Enter` (atau `Alt+1..9`) | Buka aplikasi terpilih / baris ke-N |
| `Tab` / `Shift+Tab` | Kategori berikutnya / sebelumnya |
| `Ctrl+1..9` | Pilih kategori langsung |
| `Ctrl+D` | Toggle favorit aplikasi terpilih |
| `Ctrl+U` | Hapus query |
| `Ctrl+W` / `Ctrl+Backspace` | Hapus satu kata |
| `Ctrl+K` | Hapus sampai akhir |
| `Ctrl+A` / `Ctrl+E` | Cursor ke awal / akhir |
| `Left`/`Right`, `Home`/`End`, `Backspace`, `Delete` | Edit query |
| `Esc`, `Ctrl+C`, `Ctrl+Q` | Tutup launcher |
| Klik kiri chip / baris | Pilih kategori / buka aplikasi |
| Klik kanan baris | Toggle favorit |
| Scroll wheel | Navigasi pilihan |

## Konfigurasi

Semua key di `[main]`, `[colors]`, `[border]` mengikuti format `fuzzel.ini` (plus beberapa key tambahan):

```ini
[main]
font=JetBrainsMono Nerd Font Mono:size=12
prompt=>
placeholder=Cari aplikasi...
width=40
lines=10
horizontal-pad=16
vertical-pad=10
icons-enabled=true
show-comments=true
categories-enabled=true
terminal=foot -e {cmd}

[colors]
background=#202030ff
text=#A6ADC8ff
message=#8E94ADff
prompt=#E8C07Dff
placeholder=#6E7389ff
input=#CDD6F4ff
match=#E8C07Dff
selection=#46485Aff
selection-text=#CDD6F4ff
selection-match=#E8C07Dff
counter=#8E94ADff
border=#46485Aff

[border]
width=0
radius=14
selection-radius=8
```

`~/.config/rushlaunch/config.ini` opsional; kalau ada, nilainya menimpa hasil bacaan `fuzzel.ini`.
Kalau `radius=0`, panel dan seleksi ikut kotak (flat). Set `radius=14` kalau mau sudut membulat.

## CLI

```sh
rushlaunch                  # jalan normal (senyap)
rushlaunch --list           # daftar kategori + aplikasi terdeteksi
rushlaunch --list --query=web --category=internet
rushlaunch --bench          # ukur scan + kecepatan search
rushlaunch --category=dev   # mulai di kategori tertentu
rushlaunch --query=fire     # prefill query
rushlaunch --debug          # log debug ke stderr
rushlaunch --version
```

## Build & Install

Butuh `zig` 0.17+, `wayland-client`, `xkbcommon`, `cairo`, `pangocairo`, `librsvg-2.0`, `pkg-config`.

```sh
cd ~/Projects/rushlaunch
zig build test
zig build -Doptimize=ReleaseFast
install -Dm755 zig-out/bin/rushlaunch ~/.local/bin/rushlaunch
```

## Bind ke MangoWM

Tambahkan di `~/.config/mango/config.conf` (tidak diubah otomatis):

```conf
bind=SUPER,space,spawn,rushlaunch
```

Bisa juga dipanggil dari compositor lain lewat keybind masing-masing selama compositor mendukung `wlr-layer-shell-unstable-v1`.
