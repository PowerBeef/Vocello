// Strict memory safety across two Swift toolchains (DW-04). Swift 6.4 annotates
// Array.withUnsafeBufferPointer, Array.withUnsafeMutableBufferPointer, withUnsafeBytes(of:),
// withUnsafePointer(to:) and withUnsafeMutablePointer(to:) @safe; Swift 6.3, which the CodeQL
// scan needs (Xcode 26.6), does not. A call to one of them needs an
// `unsafe` marker under 6.3 that 6.4 reports as unnecessary, and warnings are errors on both.
// These @safe forwards absorb the difference in one place: each spells its one call the way the
// compiler building it requires, and their callers need no marker under either toolchain.
// Retire them, and use the standard library names again, once CodeQL can scan Swift 6.4.

extension Array {
    /// `withUnsafeBufferPointer` that needs no `unsafe` marker under Swift 6.3 or 6.4.
    @safe @inlinable
    public func withBufferPointer<Result>(
        _ body: (UnsafeBufferPointer<Element>) throws -> Result
    ) rethrows -> Result {
#if compiler(>=6.4)
        try withUnsafeBufferPointer(body)
#else
        unsafe try withUnsafeBufferPointer(body)
#endif
    }

    /// `withUnsafeMutableBufferPointer` that needs no `unsafe` marker under Swift 6.3 or 6.4.
    @safe @inlinable
    public mutating func withMutableBufferPointer<Result>(
        _ body: (inout UnsafeMutableBufferPointer<Element>) throws -> Result
    ) rethrows -> Result {
#if compiler(>=6.4)
        try withUnsafeMutableBufferPointer(body)
#else
        unsafe try withUnsafeMutableBufferPointer(body)
#endif
    }
}

/// `withUnsafeBytes(of:_:)` that needs no `unsafe` marker under Swift 6.3 or 6.4.
@safe @inlinable
public func withValueBytes<T, Result>(
    of value: T,
    _ body: (UnsafeRawBufferPointer) throws -> Result
) rethrows -> Result {
#if compiler(>=6.4)
    try withUnsafeBytes(of: value, body)
#else
    unsafe try withUnsafeBytes(of: value, body)
#endif
}

/// `withUnsafeBytes(of: &value, _:)` that needs no `unsafe` marker under Swift 6.3 or 6.4.
@safe @inlinable
public func withValueBytes<T, Result>(
    of value: inout T,
    _ body: (UnsafeRawBufferPointer) throws -> Result
) rethrows -> Result {
#if compiler(>=6.4)
    try withUnsafeBytes(of: &value, body)
#else
    unsafe try withUnsafeBytes(of: &value, body)
#endif
}

/// `withUnsafePointer(to: &value, _:)` that needs no `unsafe` marker under Swift 6.3 or 6.4.
@safe @inlinable
public func withValuePointer<T, Result>(
    to value: inout T,
    _ body: (UnsafePointer<T>) throws -> Result
) rethrows -> Result {
#if compiler(>=6.4)
    try withUnsafePointer(to: &value, body)
#else
    unsafe try withUnsafePointer(to: &value, body)
#endif
}

/// `withUnsafeMutablePointer(to: &value, _:)` that needs no `unsafe` marker under Swift 6.3 or 6.4.
@safe @inlinable
public func withMutableValuePointer<T, Result>(
    to value: inout T,
    _ body: (UnsafeMutablePointer<T>) throws -> Result
) rethrows -> Result {
#if compiler(>=6.4)
    try withUnsafeMutablePointer(to: &value, body)
#else
    unsafe try withUnsafeMutablePointer(to: &value, body)
#endif
}
