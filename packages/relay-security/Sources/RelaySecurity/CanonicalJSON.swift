import Foundation
import JavaScriptCore

public enum RelayError: Error { case invalidProtocol, unavailableKeychain(Int32) }

/// RFC 8785 sorting with JavaScriptCore's ECMAScript number/string serializer.
/// JSON is passed as a function argument, never evaluated as executable code.
public enum CanonicalJSON {
    public static func normalize(_ raw: Data) throws -> Data {
        guard raw.count <= 1_048_576, let text = String(data: raw, encoding: .utf8),
              let context = JSContext() else { throw RelayError.invalidProtocol }
        let function = context.evaluateScript(#"""
        (function(text) {
          function check(s) {
            for (let i=0;i<s.length;i++) {
              const c=s.charCodeAt(i);
              if(c>=0xd800 && c<=0xdbff) {
                const next=s.charCodeAt(++i);
                if(!(next>=0xdc00 && next<=0xdfff)) throw new Error('invalid Unicode');
              } else if(c>=0xdc00 && c<=0xdfff) throw new Error('invalid Unicode');
            }
          }
          function encode(v) {
            if(v===null) return 'null';
            if(typeof v==='string') { check(v); return JSON.stringify(v); }
            if(typeof v==='number') {
              if(!Number.isFinite(v)) throw new Error('invalid number');
              return JSON.stringify(v);
            }
            if(typeof v==='boolean') return JSON.stringify(v);
            if(Array.isArray(v)) return '['+v.map(encode).join(',')+']';
            return '{'+Object.keys(v).sort().map(k=>{
              check(k); return JSON.stringify(k)+':'+encode(v[k]);
            }).join(',')+'}';
          }
          return encode(JSON.parse(text));
        })
        """#)
        guard let result = function?.call(withArguments: [text]), context.exception == nil,
              let encoded = result.toString() else { throw RelayError.invalidProtocol }
        return Data(encoded.utf8)
    }

    public static func encode(_ object: Any) throws -> Data {
        try checkNativeNumbers(object)
        return try normalize(JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
    }

    private static func checkNativeNumbers(_ value: Any) throws {
        if let values = value as? NSDictionary {
            for item in values.allValues { try checkNativeNumbers(item) }
        } else if let values = value as? NSArray {
            for item in values { try checkNativeNumbers(item) }
        } else if let number = value as? NSNumber {
            guard number.doubleValue.isFinite else { throw RelayError.invalidProtocol }
            let kind = String(cString: number.objCType)
            if "cCsSiIlLqQ".contains(kind), abs(number.doubleValue) > 9_007_199_254_740_991 {
                throw RelayError.invalidProtocol
            }
            if number is NSDecimalNumber, number.decimalValue != NSNumber(value: number.doubleValue).decimalValue {
                throw RelayError.invalidProtocol
            }
        }
    }

    public static func object(_ raw: Data, limit: Int = 1_048_576) throws -> [String: Any] {
        guard raw.count <= limit, try normalize(raw) == raw,
              let text=String(data: raw, encoding: .utf8), let context=JSContext(),
              let parsed=context.evaluateScript("JSON.parse")?.call(withArguments: [text]),
              context.exception == nil, let object=parsed.toObject() as? [String: Any] else {
            throw RelayError.invalidProtocol
        }
        // Parse with the same ECMAScript binary64 engine as JCS, avoiding Foundation
        // Decimal double-rounding. Nested NSString keys retain distinct Unicode sequences.
        // Raw equality above rejects duplicate keys and noncanonical numeric/string encodings.
        guard try encode(object) == raw else { throw RelayError.invalidProtocol }
        return object
    }
}
