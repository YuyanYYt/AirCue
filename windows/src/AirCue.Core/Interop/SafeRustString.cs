using System.Runtime.InteropServices;
using System.Text;

namespace AirCue.Core.Interop;

/// <summary>
/// Owns a heap-allocated, NUL-terminated UTF-8 C string returned by <c>cptdive_core</c>
/// and guarantees it is released exactly once via <see cref="CoreNative.cpt_free"/>.
/// </summary>
public sealed class SafeRustString : SafeHandle
{
    /// <summary>Hard upper bound when scanning returned native strings for NUL termination (4 MiB).</summary>
    public const int MaxReadableBytes = 4 * 1024 * 1024;

    /// <summary>Initializes an empty invalid handle.</summary>
    public SafeRustString() : base(invalidHandleValue: nint.Zero, ownsHandle: true)
    {
    }

    /// <summary>Takes ownership of a raw pointer returned by <c>cpt_validate*</c>, <c>cpt_review*</c>, or <c>cpt_parse_dsl*</c>.</summary>
    public static SafeRustString TakeOwnership(nint nativePointer)
    {
        var wrapper = new SafeRustString();
        wrapper.SetHandle(nativePointer);
        return wrapper;
    }

    /// <inheritdoc />
    public override bool IsInvalid => handle == nint.Zero;

    /// <summary>
    /// Reads the owned NUL-terminated UTF-8 string without releasing ownership.
    /// Returns <c>null</c> if the handle is invalid or exceeds <see cref="MaxReadableBytes"/>.
    /// </summary>
    public unsafe string? ReadUtf8()
    {
        if (IsInvalid || IsClosed)
        {
            return null;
        }

        byte* ptr = (byte*)handle;
        int len = 0;
        while (len < MaxReadableBytes && ptr[len] != 0)
        {
            len++;
        }

        if (len == MaxReadableBytes)
        {
            return null;
        }

        return Encoding.UTF8.GetString(ptr, len);
    }

    /// <summary>Copies the owned NUL-terminated UTF-8 bytes into a managed array.</summary>
    public unsafe byte[]? ReadUtf8Bytes()
    {
        if (IsInvalid || IsClosed)
        {
            return null;
        }

        byte* ptr = (byte*)handle;
        int len = 0;
        while (len < MaxReadableBytes && ptr[len] != 0)
        {
            len++;
        }

        if (len == MaxReadableBytes)
        {
            return null;
        }

        var copy = new byte[len];
        new ReadOnlySpan<byte>(ptr, len).CopyTo(copy);
        return copy;
    }

    /// <inheritdoc />
    protected override bool ReleaseHandle()
    {
        nint toFree = handle;
        handle = nint.Zero;
        if (toFree != nint.Zero)
        {
            CoreNative.cpt_free(toFree);
        }
        return true;
    }
}
