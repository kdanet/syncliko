// Runs the XAML compiler of the Windows App SDK under Mono, which lacks two things: the metadata reader (see kernel32.c) and casts of COM
// objects to interfaces that are not marked as imported. The mark is added to a temporary copy.
using System;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Mono.Cecil;
static class Host {
    [DllImport("/usr/local/lib/xamlc/kernel32.so")] static extern IntPtr Dispenser();
    [DllImport("/usr/local/lib/xamlc/kernel32.so")] static extern int Detour(IntPtr from, IntPtr to);
    static object Mine(Guid cls, Guid iid) { return Marshal.GetObjectForIUnknown(Dispenser()); }
    static object Unique(IntPtr p) { return Marshal.GetObjectForIUnknown(p); }
    static Type AttributeType(CustomAttributeData d) { return d.Constructor.DeclaringType; }
    static IntPtr Code(Type t, string name) { var m = t.GetMethod(name, BindingFlags.Static | BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic).MethodHandle; RuntimeHelpers.PrepareMethod(m); return m.GetFunctionPointer(); }
    static int Main(string[] a) {
        Detour(Code(typeof(RuntimeEnvironment), "GetRuntimeInterfaceAsObject"), Code(typeof(Host), "Mine"));
        Detour(Code(typeof(Marshal), "GetUniqueObjectForIUnknown"), Code(typeof(Host), "Unique"));
        Detour(Code(typeof(CustomAttributeData), "get_AttributeType"), Code(typeof(Host), "AttributeType"));
        var dir = Path.GetDirectoryName(a[0]);
        AppDomain.CurrentDomain.AssemblyResolve += (s, e) => { var p = Path.Combine(dir, new AssemblyName(e.Name).Name + ".dll"); return File.Exists(p) ? Assembly.LoadFrom(p) : null; };
        var m = ModuleDefinition.ReadModule(a[0]);
        foreach (var t in m.GetTypes().Where(t => t.IsInterface && t.CustomAttributes.Any(c => c.AttributeType.Name == "GuidAttribute"))) t.IsImport = true;
        // It looks for some of its own messages under a name they don't have.
        var words = m.Resources.OfType<EmbeddedResource>().FirstOrDefault(r => r.Name == "Microsoft.Windows.UI.Xaml.Build.Tasks.ErrorMessages.resources");
        if (words != null) m.Resources.Add(new EmbeddedResource("Microsoft.UI.Xaml.Markup.Compiler.ErrorMessages.resources", ManifestResourceAttributes.Public, words.GetResourceData()));
        var copy = Path.Combine(Path.GetTempPath(), "xamlc-" + System.Diagnostics.Process.GetCurrentProcess().Id + ".exe");
        m.Write(copy);
        var program = Assembly.LoadFrom(copy); // it reads itself by its path
        try { return (int)program.EntryPoint.Invoke(null, new object[] { a.Skip(1).ToArray() }); } finally { File.Delete(copy); }
    }
}
