#!/bin/bash
# Compiles the window on Linux, XAML included, with the XAML compiler of the Windows App SDK itself. It is a program for .NET Framework, so
# it runs under Mono with a few missing pieces filled in. Nothing is linked or started: the result is only good for finding mistakes.
#   docker run --rm -v "$PWD:/src:ro" mcr.microsoft.com/dotnet/sdk:10.0 bash /src/windows/tools/xaml-on-linux/check.sh [win-arm64]
set -e
here=$(cd "$(dirname "$0")" && pwd)
window=$here/../../src/Syncliko.Window
rid=${1:-win-x64}
out=${OUT:-/tmp/artifacts}
lib=/usr/local/lib/xamlc

if ! command -v mcs gcc > /dev/null 2>&1 || [ ! -e $lib ]; then
    apt-get update > /dev/null
    apt-get install -y --no-install-recommends mono-mcs mono-runtime mono-devel mono-utils gcc libc6-dev > /dev/null
fi
mkdir -p $lib
cp "$(find /usr/lib/mono/gac/Mono.Cecil -name Mono.Cecil.dll | head -1)" $lib/
gcc -shared -fPIC -o $lib/kernel32.so "$here/kernel32.c" -ldl
mcs -r:$lib/Mono.Cecil.dll -out:$lib/host.exe "$here/host.cs"
sed "s#</configuration>#<dllmap dll=\"kernel32.dll\" target=\"$lib/kernel32.so\"/><dllmap dll=\"kernel32\" target=\"$lib/kernel32.so\"/></configuration>#" /etc/mono/config > $lib/mono.config
coreclr=$(dirname "$(find /usr/share/dotnet/shared/Microsoft.NETCore.App -name libcoreclr.so | sort -V | tail -1)")
cat > $lib/xamlc <<X
#!/bin/bash
export CORECLR=$coreclr MONO_CONFIG=$lib/mono.config
exec mono -O=-inline,-intrins $lib/host.exe "\$XAML_COMPILER" "\$@"
X
chmod +x $lib/xamlc

cd "$window"
dotnet restore -r $rid --artifacts-path $out -v q
packages=$(dotnet nuget locals global-packages -l | sed 's/.*: //')
sdk=$packages/microsoft.windowsappsdk.winui/$(sed -n 's/.*WindowsAppSDK.WinUI" Version="\([^"]*\)".*/\1/p' Syncliko.Window.csproj)
export XAML_COMPILER=$sdk/tools/net472/XamlCompiler.exe
# Merges manifests on Windows. For a check the first one will do.
find "$packages/microsoft.windows.sdk.buildtools" -name mt.exe | while read -r mt; do
    printf '#!/bin/bash\nwhile [ $# -gt 0 ]; do case "$1" in -manifest) in="$2"; shift;; -out:*) out="${1#-out:}";; esac; shift; done\ncp "$in" "$out"\n' > "$mt"
    chmod +x "$mt"
done
dotnet build --no-restore -m:4 -r $rid --artifacts-path $out -t:PrepareForBuild,ResolveReferences,PrepareResources,Compile \
    -p:XamlCompilerExePath=$lib/xamlc -p:DisableXbfGeneration=true

# The compiler doesn't look for resources: a wrong name would show only when the page opens.
known=$(cat "$sdk"/lib/net*/Microsoft.WinUI/Themes/generic.xaml ./*.xaml | grep -o 'x:Key="[^"]*"' | cut -d'"' -f2 | sort -u)
used=$(grep -oh '{\(Static\|Theme\)Resource [^}]*}' ./*.xaml | sed 's/.* \(.*\)}/\1/' | sort -u)
missing=$(comm -13 <(echo "$known") <(echo "$used"))
[ -z "$missing" ] || { echo "Unknown resources: $missing"; exit 1; }
echo "The window compiles for $rid, and all $(echo "$used" | wc -l) resources it uses exist."
