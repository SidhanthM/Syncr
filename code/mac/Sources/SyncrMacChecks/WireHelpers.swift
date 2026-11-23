import Foundation
import SyncrCore

// The checks reach the codec the way the app does: bytes in, the core's `LinkMessage` out, and back.

/// One JSON text read through the core's codec, as a phone's message arrives (after the kind byte).
func decodeText(_ text: String) throws -> DecodedMessage { try LinkCodec.decode(Data([0x4A]) + Data(text.utf8)) }

/// The message a JSON text decodes to; a failure when the codec refuses or ignores it.
func parseControl(_ text: String) throws -> LinkControl {
    guard let message = try decodeText(text).message else { throw CheckFailure(description: "ignored: \(text.prefix(80))") }
    return message
}

/// True when the codec refuses the text (the connection would close).
func refused(_ text: String) -> Bool { (try? decodeText(text)) == nil }

/// What the codec writes for a message, as the JSON object a reader sees.
func writtenJSON(_ c: LinkControl) throws -> NSDictionary {
    guard let object = try JSONSerialization.jsonObject(with: Data(encodeLinkMessage(message: c)).dropFirst()) as? NSDictionary else { throw CheckFailure(description: "not an object") }
    return object
}

/// A message written and read back.
func roundTripped(_ c: LinkControl) throws -> LinkControl {
    guard let message = try LinkCodec.decode(Data(encodeLinkMessage(message: c))).message else { throw CheckFailure(description: "\(c) did not read back") }
    return message
}
