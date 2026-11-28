"""Link a Swift regression executable to the locally built Debug app."""
from pathlib import Path
import plistlib
import subprocess
import sys
import uuid


def build_probe(source, directory):
    root = Path(__file__).resolve().parents[1]
    source = Path(source).resolve()
    products = root / "DerivedData/Build/Products/Debug"
    library = products / "Sentlu.app/Contents/MacOS/Sentlu.debug.dylib"
    name = "Sentlu" + source.stem + "Tests"
    contents = Path(directory).resolve() / (name + ".app") / "Contents"
    binary = contents / "MacOS" / name
    binary.parent.mkdir(parents=True, exist_ok=True)
    declarations = plistlib.loads((products / "Sentlu.app/Contents/Info.plist").read_bytes()).get("UTExportedTypeDeclarations", [])
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.sentlu.tests." + uuid.uuid4().hex,
        "CFBundlePackageType": "APPL", "CFBundleExecutable": name, "UTExportedTypeDeclarations": declarations,
    }))
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-I", products, "-I", products / "include",
                    "-Xlinker", "-rpath", "-Xlinker", library.parent, library, source, "-o", binary], check=True)
    return binary


if __name__ == "__main__":
    print(build_probe(sys.argv[1], sys.argv[2]))
