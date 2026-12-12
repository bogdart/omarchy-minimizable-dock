#!/bin/bash
#
# icon-mono.sh — render app icons as theme-tinted monochrome PNGs, cached.
#
#   icon-mono.sh <cache-dir> <dark> <light> <px> <source>...
#
# Each source is an icon path (or file:// URL) as the dock resolved it. The
# icon is rasterised at <px> pixels, reduced to luminance, and that luminance
# is mapped onto the ramp <dark> -> <light> — the dock's frame colour and its
# background, darker first — so an icon's body takes the frame's exact colour
# and nothing in it is ever darker (on a dark theme: brighter) than that.
# A result lands in
# <cache-dir>, named after the source so the same icon is rendered once per
# theme and size, and is reused as long as it is newer than its source.
#
# For every source that ends up with a rendering, one line is printed:
#
#   <source><TAB><rendered-png-path>?v=<mtime>
#
# The ?v= query changes whenever the rendering does, so the dock's image
# cache never holds on to an older one.
#
# Sources that cannot be rendered (no file, unsupported scheme, a converter
# failure) print nothing and the dock falls back to the original icon. The
# exit status is always 0: a broken icon must not take the whole batch down.
#
# With ICON_MONO_SKIP_OMARCHY=1 in the environment, icons Omarchy has already
# drawn in the theme's colours (its icon set, linked from the user's icon dir
# into ~/.local/state/omarchy/current/icons) print nothing, so the dock shows
# them as they are and tints only the rest.
#
# Needs ImageMagick (`magick`); SVG sources also use `rsvg-convert` when it is
# available and ImageMagick's own RSVG delegate otherwise.

set -u

(( $# >= 4 )) || exit 0
cache=$1 dark=$2 light=$3 px=$4
shift 4

command -v magick >/dev/null 2>&1 || exit 0
[[ $px =~ ^[0-9]+$ && $px -gt 0 ]] || exit 0
[[ $dark =~ ^#[0-9a-fA-F]{6}$ && $light =~ ^#[0-9a-fA-F]{6}$ ]] || exit 0

# The cache path is predictable and generated files are written into it by
# external converters (magick, rsvg-convert), so check before trusting it: a
# symlink here would redirect every one of those writes. This is best-effort
# tooling, so anything unexpected bails out quietly and the dock simply keeps
# the apps' own colour icons.
[[ -L $cache ]] && { echo "icon-mono: $cache is a symlink; refusing to use it" >&2; exit 0; }
mkdir -p -m 700 -- "$cache" 2>/dev/null || exit 0
[[ -d $cache && ! -L $cache ]] || { echo "icon-mono: $cache is not a directory" >&2; exit 0; }
[[ -O $cache ]] || { echo "icon-mono: $cache is not owned by you; refusing to write there" >&2; exit 0; }
# Private: nobody else gets to drop files in here between our check and a write.
chmod 700 -- "$cache" 2>/dev/null || true

# Any temporary file still around when we leave is ours to clean up.
mono_tmp="" mono_gray=""
cleanup_tmp() { [[ -n $mono_tmp ]] && rm -f -- "$mono_tmp"; [[ -n $mono_gray ]] && rm -f -- "$mono_gray"; return 0; }
trap cleanup_tmp EXIT

# The ramp every icon's luminance is looked up in.
ramp=( \( -size 1x256 "gradient:${dark}-${light}" \) )

# Renders one rasterised, grey, alpha-preserving icon ($1) into $2.
#
# Luminance is normalised per icon first, so every icon spans the whole ramp:
# its darkest tone becomes the frame colour whether it shipped black or pale
# (Chromium's white-centred ring), and its brightest the background. The
# range is measured over opaque pixels only — `-auto-level` cannot be used,
# because transparent pixels carry garbage colour after a resize (wildly out
# of range on an HDRI build) and an icon's own soft drop shadow would
# otherwise pin the dark end. Then a gentle S-curve for body-versus-detail
# contrast and the lookup. Only RGB is touched: alpha is the icon's shape.
tint() {
  local gray=$1 out=$2 lo hi level=()
  lo=$(magick "$gray" \( +clone -alpha extract -threshold 50% -negate \) -alpha off -compose Lighten -composite -format '%[fx:100*minima]' info: 2>/dev/null)
  hi=$(magick "$gray" \( +clone -alpha extract -threshold 50% \) -alpha off -compose Darken -composite -format '%[fx:100*maxima]' info: 2>/dev/null)
  # A nearly flat icon (one tone, a thin outline) is left alone rather than
  # blown up into noise.
  if [[ -n $lo && -n $hi ]] && awk -v l="$lo" -v h="$hi" 'BEGIN { exit !(h - l > 20) }'; then
    level=(-level "${lo}%,${hi}%")
  fi
  magick "$gray" -background white -alpha background \
    -channel RGB "${level[@]}" -sigmoidal-contrast 4x50% +channel \
    "${ramp[@]}" -channel RGB -clut +channel "png32:$out" 2>/dev/null
}

urldecode() {
  local s=${1//+/ }
  printf '%b' "${s//%/\\x}"
}

# Icon theme lookup for the `image://icon/<name>` sources Quickshell hands
# out when no indexed file matched: the configured theme first (plus what it
# inherits), then hicolor and Adwaita, preferring a scalable SVG and otherwise
# the largest raster. Only ever runs on a cache miss.
icon_dirs=()
icon_themes=()
icon_theme_setup() {
  (( ${#icon_dirs[@]} )) && return
  local d t theme inherits
  [[ -d $HOME/.icons ]] && icon_dirs+=("$HOME/.icons")
  [[ -d $HOME/.local/share/icons ]] && icon_dirs+=("$HOME/.local/share/icons")
  local IFS=:
  for d in ${XDG_DATA_DIRS:-/usr/local/share:/usr/share}; do
    [[ -d $d/icons ]] && icon_dirs+=("$d/icons")
  done
  unset IFS
  theme=$(gsettings get org.gnome.desktop.interface icon-theme 2>/dev/null | tr -d "'")
  [[ -n $theme ]] || theme=$(sed -n 's/^gtk-icon-theme-name *= *//p' "$HOME/.config/gtk-3.0/settings.ini" 2>/dev/null | head -1)
  icon_themes=()
  [[ -n $theme ]] && icon_themes+=("$theme")
  for d in "${icon_dirs[@]}"; do
    [[ -n $theme && -f $d/$theme/index.theme ]] || continue
    inherits=$(sed -n 's/^Inherits *= *//p' "$d/$theme/index.theme" | head -1)
    local IFS=,
    for t in $inherits; do icon_themes+=("$t"); done
    unset IFS
    break
  done
  icon_themes+=(hicolor Adwaita)
}

# Ranks candidate files: SVG beats any raster, rasters by pixel size (with
# @2x counting double), "scalable" dirs high; prints the best.
pick_best() {
  awk '
    {
      score = 0
      if ($0 ~ /\.svgz?$/) score = 1000000
      else if (match($0, /\/[0-9]+x[0-9]+(@[0-9]+x)?\//)) {
        seg = substr($0, RSTART + 1, RLENGTH - 2)
        split(seg, parts, /x|@/)
        score = parts[1] + 0
        if (seg ~ /@2x/) score *= 2
      }
      if (score > best) { best = score; path = $0 }
    }
    END { if (path != "") print path }
  '
}

resolve_icon_name() {
  local name=$1 d t found
  [[ $name =~ ^[A-Za-z0-9._+-]+$ ]] || return 1
  icon_theme_setup
  for t in "${icon_themes[@]}"; do
    for d in "${icon_dirs[@]}"; do
      [[ -d $d/$t ]] || continue
      found=$(find "$d/$t" \( -name "$name.svg" -o -name "$name.svgz" -o -name "$name.png" \) 2>/dev/null | pick_best)
      [[ -n $found ]] && { printf '%s' "$found"; return 0; }
    done
  done
  for found in "/usr/share/pixmaps/$name.svg" "/usr/share/pixmaps/$name.png"; do
    [[ -f $found ]] && { printf '%s' "$found"; return 0; }
  done
  return 1
}

# The rendering's path with its modification time on it as a query, so an
# icon re-rendered in place under the same name is a new URL to the dock and
# its image cache loads it instead of showing the previous rendering.
skip_omarchy=${ICON_MONO_SKIP_OMARCHY:-}
omarchy_drawn="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/current/icons/"
is_omarchy_drawn() {
  local real
  real=$(readlink -f -- "$1" 2>/dev/null) || return 1
  [[ $real == "$omarchy_drawn"* ]]
}

versioned() {
  printf '%s?v=%s' "$1" "$(stat -c %.9Y -- "$1" 2>/dev/null || echo 0)"
}

for source in "$@"; do
  # Omarchy 4.6 puts "?theme=<revision>" on the icons it redraws in place on
  # every theme switch, to make images reload. That is not part of the file's
  # name, so it is dropped for the lookup and for the cache name: one
  # rendering per icon, re-rendered when the redrawn source is newer.
  path=${source%%[?#]*}
  # Cache entries are named after the source as the dock phrased it, so a
  # themed name maps to the same file every time without a lookup first.
  out="$cache/$(printf '%s' "$path" | sed 's|.*/||; s/\.\(png\|svgz\?\)$//; s/[^A-Za-z0-9._-]/_/g')-$(printf '%s' "$path" | md5sum | cut -c1-10).png"
  # A themed name is only known to be Omarchy's once it is resolved, so the
  # shortcut is off while those are being skipped.
  if [[ -z $skip_omarchy && -f $out && $path == image://* ]]; then
    printf '%s\t%s\n' "$source" "$(versioned "$out")"
    continue
  fi
  case $path in
    file://*) path=$(urldecode "${path#file://}") ;;
    image://icon/*) path=$(resolve_icon_name "$(urldecode "${path#image://icon/}")") || continue ;;
    /*) ;;
    *) continue ;;  # qrc:, another provider, a bare name — nothing to read
  esac
  [[ -f $path ]] || continue
  [[ -n $skip_omarchy ]] && is_omarchy_drawn "$path" && continue

  if [[ ! -f $out || $path -nt $out ]]; then
    tmp=$(mktemp "$cache/.mono.XXXXXX") || continue
    gray=$(mktemp "$cache/.gray.XXXXXX") || { rm -f -- "$tmp"; continue; }
    mono_tmp=$tmp mono_gray=$gray
    ok=0
    # Rasterise at the target size and reduce to luminance; `-clamp` discards
    # the out-of-range values a resize leaves in transparent pixels.
    if [[ ${path,,} == *.svg || ${path,,} == *.svgz ]] && command -v rsvg-convert >/dev/null 2>&1; then
      rsvg-convert -w "$px" -h "$px" --keep-aspect-ratio "$path" 2>/dev/null \
        | magick png:- -clamp -colorspace Gray -colorspace sRGB "png32:$gray" 2>/dev/null && ok=1
    else
      magick -background none -density 384 "$path" -resize "${px}x${px}" -clamp -colorspace Gray -colorspace sRGB "png32:$gray" 2>/dev/null && ok=1
    fi
    (( ok )) && [[ -s $gray ]] && tint "$gray" "$tmp" || ok=0
    rm -f -- "$gray"; mono_gray=""
    if (( ok )) && [[ -s $tmp ]]; then
      # Same directory, so this is an atomic replace rather than a partial file
      # any reader could catch mid-write.
      mv -f -- "$tmp" "$out"
      mono_tmp=""
    else
      rm -f -- "$tmp"; mono_tmp=""
      continue
    fi
  fi

  printf '%s\t%s\n' "$source" "$(versioned "$out")"
done

# Housekeeping: every theme, ink, contrast, and size ever shown leaves its own
# folder. Mark this one as in use and drop siblings nothing has touched in two
# weeks — a theme switched back to sooner than that is still instant.
touch "$cache" 2>/dev/null
find "$(dirname "$cache")" -mindepth 1 -maxdepth 1 -type d -mtime +14 -exec rm -rf {} + 2>/dev/null

exit 0
