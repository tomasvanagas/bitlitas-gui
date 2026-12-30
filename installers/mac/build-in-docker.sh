#!/bin/sh
#
# Builds the macOS app. This runs inside the build-env-macos container (see
# Dockerfile.macos), with the source tree mounted at /bitlitas-gui. It does what
# "make release" followed by "make deploy" do on a real Mac, where the second
# step relies on macdeployqt, a tool that only runs on macOS.
#
#   THREADS=<n>   CPU threads to use (default: 1)
#
set -e

HOST="${MAC_HOST:-x86_64-apple-darwin11}"
PREFIX="${MAC_PREFIX:-/depends/$HOST}"
SOURCE="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD="$SOURCE/build/$HOST/release"
APP="$BUILD/bin/bitlitas-wallet-gui.app"
CONTENTS="$APP/Contents"

# The cross tools are installed with the host name in front; fall back to the plain name.
tool() {
    if [ -x "$PREFIX/native/bin/$HOST-$1" ]; then
        echo "$PREFIX/native/bin/$HOST-$1"
    else
        echo "$PREFIX/native/bin/$1"
    fi
}
OTOOL="$(tool otool)"
INSTALL_NAME_TOOL="$(tool install_name_tool)"

# git refuses to read a repository owned by another user, which is the case when the
# container runs as root on a tree mounted from the host. CMake asks git for the version.
if [ "$(stat -c %u "$SOURCE")" != "$(id -u)" ]; then
    git config --global --add safe.directory '*' || true
fi

echo "==> Configuring"
mkdir -p "$BUILD"
cd "$BUILD"
# _qt5gui_OPENGL_INCLUDE_DIR: Qt's CMake files look for gl.h under /System, which only
# exists on a Mac; here the header is inside the SDK.
# Qt5Gui_OpenGL_LIBRARY, Qt5Gui_AGL_LIBRARY: left empty so that Qt's CMake files do not
# add the OpenGL and AGL framework folders to the link line. The SDK only has stub
# files there, and this CMake version would pass the folders to the linker as files.
# The app does not call OpenGL itself; the Qt frameworks link it on their own.
# CMAKE_CXX_STANDARD_LIBRARIES: the libraries from depends are built for macOS 10.8 and
# this code for 10.13, which makes the linker pull Boost.Locale's character-set code
# into some programs; that code needs libiconv.
cmake \
    -D CMAKE_TOOLCHAIN_FILE="$PREFIX/share/toolchain.cmake" \
    -D CMAKE_PREFIX_PATH="$PREFIX" \
    -D CMAKE_BUILD_TYPE=Release \
    -D DEV_MODE=OFF \
    -D BUILD_TAG=mac-x64 \
    -D _qt5gui_OPENGL_INCLUDE_DIR="$PREFIX/native/SDK/System/Library/Frameworks/OpenGL.framework/Headers" \
    -D Qt5Gui_OpenGL_LIBRARY= \
    -D Qt5Gui_AGL_LIBRARY= \
    -D CMAKE_CXX_STANDARD_LIBRARIES="$PREFIX/lib/libiconv.a" \
    "$SOURCE"

echo "==> Compiling"
make -j"${THREADS:-1}"

echo "==> Bundling Qt into the app"
rm -rf "$CONTENTS/Frameworks" "$CONTENTS/PlugIns" "$CONTENTS/Resources/qml"
mkdir -p "$CONTENTS/Frameworks" "$CONTENTS/PlugIns" "$CONTENTS/Resources/qml"

# Qt plugins and QML modules
for dir in platforms styles imageformats iconengines printsupport bearer mediaservice audio; do
    if [ -d "$PREFIX/plugins/$dir" ]; then
        mkdir -p "$CONTENTS/PlugIns/$dir"
        cp -a "$PREFIX/plugins/$dir/." "$CONTENTS/PlugIns/$dir/"
    fi
done
cp -a "$PREFIX/qml/." "$CONTENTS/Resources/qml/"

# Tells Qt where the two folders above are, relative to Contents
printf '[Paths]\nPlugins = PlugIns\nImports = Resources/qml\nQml2Imports = Resources/qml\n' > "$CONTENTS/Resources/qt.conf"

# Qt frameworks: those the app, the plugins and the QML modules link to, and then
# whatever those frameworks link to in turn.
qt_frameworks_of() {
    "$OTOOL" -L "$1" | sed -n 's|.*@rpath/\(Qt[A-Za-z0-9]*\)\.framework.*|\1|p'
}
if [ -x "$OTOOL" ]; then
    pending="$( { qt_frameworks_of "$CONTENTS/MacOS/bitlitas-wallet-gui"
                  find "$CONTENTS/PlugIns" "$CONTENTS/Resources/qml" -name '*.dylib' | while read -r lib; do qt_frameworks_of "$lib"; done
                } | sort -u )"
    while [ -n "$pending" ]; do
        found=""
        for name in $pending; do
            if [ ! -d "$CONTENTS/Frameworks/$name.framework" ]; then
                cp -a "$PREFIX/lib/$name.framework" "$CONTENTS/Frameworks/"
                found="$found $(qt_frameworks_of "$CONTENTS/Frameworks/$name.framework/Versions/5/$name")"
            fi
        done
        pending="$(echo $found | tr ' ' '\n' | sort -u)"
    done
else
    echo "    otool not found, copying every Qt framework"
    cp -a "$PREFIX"/lib/Qt*.framework "$CONTENTS/Frameworks/"
fi

# The app was linked against Qt in the build prefix; make it look inside the bundle.
"$INSTALL_NAME_TOOL" -add_rpath @executable_path/../Frameworks "$CONTENTS/MacOS/bitlitas-wallet-gui"
"$INSTALL_NAME_TOOL" -delete_rpath "$PREFIX/lib" "$CONTENTS/MacOS/bitlitas-wallet-gui" 2>/dev/null || true

# Headers and build metadata are not needed at run time
find "$APP" \( -name Headers -o -name '*.dSYM' -o -name '*.prl' \) -prune -exec rm -rf {} +

echo "==> Packing"
cd "$BUILD/bin"
rm -f bitlitas-gui-mac-x64.zip
zip -qry bitlitas-gui-mac-x64.zip bitlitas-wallet-gui.app

echo "==> Done: $APP"
ls "$CONTENTS/MacOS" "$CONTENTS/Frameworks"
du -sh "$APP" bitlitas-gui-mac-x64.zip
