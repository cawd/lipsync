import ExpoModulesCore
import Foundation

/// A value built directly in the JavaScript runtime. Expo's own conversions
/// can't create typed arrays or carry arbitrary JSON.
struct DataValue: AnyArgument, Sendable {
    enum Content: Sendable {
        case null
        case number(Double)
        case bool(Bool)
        case string(String)
        case array([Content])
        case object([(String, Content)])
        case numbers([String: Double])
        case floats([Float])
        case indices([UInt16])
        /// `{ topic, data }` from validated JSON text.
        case message(topic: String, json: String)
        /// Resolved on the JS thread just before delivery. Nil drops the event.
        case deferred(@Sendable () -> Content?)
    }
    let content: Content

    init(_ content: Content) { self.content = content }
    static func getDynamicType() -> AnyDynamicType { Converter() }

    private struct Converter: AnyDynamicType {
        var description: String { "DataValue" }
        func wraps<T>(_ type: T.Type) -> Bool { type == DataValue.self }
        func equals(_ type: AnyDynamicType) -> Bool { type is Converter }
        func cast(jsValue: borrowing JavaScriptValue, appContext: AppContext) throws -> Any {
            throw invalidDataArgument("DataValue is read-only")
        }
        func cast<T>(_ value: T, appContext: AppContext) throws -> Any { value }
        func convertResult<T>(_ result: T, appContext: AppContext) throws -> Any { result }
        func castToJS<T>(_ value: T, appContext: AppContext) throws -> JavaScriptValue {
            try castToJS(value, appContext: appContext, in: appContext.runtime)
        }
        func castToJS<T>(_ value: T, appContext: AppContext, in runtime: JavaScriptRuntime) throws -> JavaScriptValue {
            guard let value = value as? DataValue else { return .null() }
            return try JavaScriptActor.assumeIsolated { try value.content.build(in: runtime) }
        }
    }
}

func invalidDataArgument(_ message: String) -> Exception {
    Exception(name: "InvalidArgument", description: message, code: "ERR_INVALID_ARGUMENT")
}

extension DataValue.Content {
    @JavaScriptActor
    func build(in runtime: JavaScriptRuntime) throws -> JavaScriptValue {
        switch self {
        case .null: return .null()
        case .number(let value): return .number(value)
        case .bool(let value): return value ? .true() : .false()
        case .string(let value): return JavaScriptValue(runtime, value)
        case .array(let items):
            let array = runtime.createArray(length: items.count)
            for (index, item) in items.enumerated() { try array.set(value: item.build(in: runtime), at: index) }
            return array.asValue()
        case .object(let fields):
            let object = runtime.createObject()
            for (key, item) in fields { object.setProperty(key, value: try item.build(in: runtime)) }
            return object.asValue()
        case .numbers(let fields):
            let object = runtime.createObject()
            for (key, value) in fields { object.setProperty(key, value: .number(value)) }
            return object.asValue()
        case .floats(let values): return try Self.typed("Float32Array", values, in: runtime)
        case .indices(let values): return try Self.typed("Uint16Array", values, in: runtime)
        case .deferred(let resolve):
            guard let content = resolve() else { throw invalidDataArgument("Dropped") }
            return try content.build(in: runtime)
        case let .message(topic, json):
            let parse = try runtime.global().getPropertyAsObject("JSON").getPropertyAsFunction("parse")
            let object = runtime.createObject()
            object.setProperty("topic", value: JavaScriptValue(runtime, topic))
            object.setProperty("data", value: try parse.call(arguments: json))
            return object.asValue()
        }
    }

    @JavaScriptActor
    private static func typed<T>(_ name: String, _ values: [T], in runtime: JavaScriptRuntime) throws -> JavaScriptValue {
        let constructor = try runtime.global().getPropertyAsFunction(name)
        let created = try constructor.callAsConstructor(values.count)
        let array = try created.asTypedArray()
        values.withUnsafeBytes { source in
            array.withUnsafeMutableBytes { target in
                if target.count == source.count { target.copyMemory(from: source) }
            }
        }
        return created
    }
}

/// Any JavaScript value, serialized with `JSON.stringify` on the JS thread.
struct DataJSON: AnyArgument, Sendable {
    /// Nil when the value is too large or has no JSON form.
    let text: String?

    static func getDynamicType() -> AnyDynamicType { Converter() }

    private struct Converter: AnyDynamicType {
        var description: String { "Json" }
        func wraps<T>(_ type: T.Type) -> Bool { type == DataJSON.self }
        func equals(_ type: AnyDynamicType) -> Bool { type is Converter }
        func cast<T>(_ value: T, appContext: AppContext) throws -> Any { value }
        func convertResult<T>(_ result: T, appContext: AppContext) throws -> Any { result }
        func castToJS<T>(_ value: T, appContext: AppContext) throws -> JavaScriptValue { .null() }

        func cast(jsValue: borrowing JavaScriptValue, appContext: AppContext) throws -> Any {
            if jsValue.isUndefined() || jsValue.isFunction() || jsValue.isSymbol() || jsValue.isBigInt() {
                throw invalidDataArgument("Expected a JSON value")
            }
            let stringify = try appContext.runtime.global().getPropertyAsObject("JSON")
                .getPropertyAsFunction("stringify")
            let result: JavaScriptValue
            do {
                result = try stringify.call(argumentCount: 1) { buffer, _ in buffer.emplace(jsValue.copy(), at: 0) }
            } catch {
                // Cycles and nested BigInts.
                throw invalidDataArgument("The value can't be serialized as JSON")
            }
            guard result.isString() else { return DataJSON(text: nil) }
            let text = result.getString()
            return DataJSON(text: text.utf8.count <= ScriptChannel.maxMessageBytes ? text : nil)
        }
    }
}
