//
//  SozlesmeDestek.swift
//  AuraVoiceTests
//
//  Sözleşme (PROXY-SOZLESMESI.md) ve uzun kayıt testlerinin ortak araçları:
//  ana bilgisayar adına göre yönlendiren sahte ağ, istek görüntüsü, gövde
//  okuyucu ve multipart ayrıştırıcı.
//
//  Sözleşme testlerinin amacı sunucuyu yazacak kişiye "istemci TAM OLARAK
//  bunu gönderiyor" demek. Bu yüzden istekler URLRequest kurucusundan değil
//  ağ katmanının gördüğü yerden (URLProtocol) yakalanıyor: başlıkların ve
//  gövdenin URLSession'dan geçtikten sonraki hâli sunucunun göreceği hâl.
//

import Testing
import Foundation
@testable import AuraVoice

// MARK: - Sahte ağ

/// Ana bilgisayar adına göre yönlendiren sahte `URLProtocol`.
///
/// NEDEN ana bilgisayara göre: `MockURLProtocol` ve `BulutURLProtocol` tek bir
/// statik işleyici tutuyor; onları paylaşan paketler aynı anda koşarsa biri
/// öbürünün yanıtını alır. Burada her test kendine özgü bir ana bilgisayar
/// adı alıyor ve işleyici o ada bağlanıyor; testler paralel koşsa da
/// birbirinin isteğini göremiyor.
final class SozlesmeURLProtocol: URLProtocol {

    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.lock(); defer { lock.unlock() }
        handlers[host] = handler
    }

    static func unregister(host: String) {
        lock.lock(); defer { lock.unlock() }
        handlers[host] = nil
    }

    static func handler(for host: String) -> Handler? {
        lock.lock(); defer { lock.unlock() }
        return handlers[host]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // Ana bilgisayar adı küçük harfe indiriliyor: URL katmanı adı
        // normalleştirebilir, kayıt da küçük harfle yapılıyor.
        let host = request.url?.host?.lowercased() ?? ""
        guard let handler = Self.handler(for: host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Bir testin sahte sunucusu: kendine özgü ana bilgisayar adı ve oturum.
///
/// Test bitince `kapat()` çağrılmalı (genelde `defer` ile); işleyici kayıtta
/// kalırsa sonraki bir test aynı adı asla almayacağı için zararsız, ama
/// kayıt defteri gereksiz büyür.
struct SozlesmeAg {

    let host: String
    let session: URLSession

    init(handler: @escaping SozlesmeURLProtocol.Handler) {
        // Tire ve büyük harf yok: ana bilgisayar adı normalleştirilse de
        // aynı kalsın.
        let tekil = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        host = "s\(tekil).sozlesme.test"
        SozlesmeURLProtocol.register(host: host, handler: handler)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SozlesmeURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    /// Sondaki eğik çizgisi olmayan taban adres metni.
    var base: String { "https://\(host)" }
    var baseURL: URL { URL(string: base)! }

    func kapat() {
        SozlesmeURLProtocol.unregister(host: host)
        session.invalidateAndCancel()
    }
}

func sozlesmeYanit(_ status: Int, _ request: URLRequest, headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(
        url: request.url ?? URL(string: "https://sozlesme.test")!,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: headers
    )!
}

// MARK: - Kayıt kutuları

/// Kilitli kayıt kutusu. Kilit yalnız EŞZAMANLI metotlarda alınıyor; async
/// bağlamdan doğrudan `lock()` çağırmak Swift 6'da yasak.
final class SozlesmeKutu<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Value] = []

    func append(_ item: Value) {
        lock.lock(); defer { lock.unlock() }
        items.append(item)
    }

    var values: [Value] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

/// Artırıp yeni değeri döndüren sayaç: işleyici "kaçıncı istek" sorusunu
/// tek adımda yanıtlayabilsin diye.
final class SozlesmeSayac: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func artir() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }

    var deger: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

// MARK: - İstek görüntüsü

/// `URLProtocol`ün gördüğü isteğin kalıcı kopyası.
///
/// `URLRequest` yerine bu tutuluyor çünkü gövde akıştan bir kez okunabiliyor;
/// okuma yakalandığı anda yapılmalı.
struct SozlesmeIstek: Sendable {

    let url: String
    let method: String
    let headers: [String: String]
    let body: Data

    init(_ request: URLRequest) {
        url = request.url?.absoluteString ?? ""
        method = request.httpMethod ?? ""
        headers = request.allHTTPHeaderFields ?? [:]
        body = sozlesmeGovde(request)
    }

    /// HTTP başlık adları büyük/küçük harf duyarsız.
    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// `X-Aura-*` başlıklarının adları — "bu uç noktada iş başlığı yok"
    /// iddiasını sınamak için.
    var auraHeaderNames: [String] {
        headers.keys.filter { $0.lowercased().hasPrefix("x-aura-") }.sorted()
    }

    func json() -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    func multipartAlanlari() -> [SozlesmeMultipartAlan] {
        guard let boundary = SozlesmeMultipart.boundary(fromContentType: header("Content-Type")) else {
            return []
        }
        return SozlesmeMultipart.parse(body, boundary: boundary)
    }
}

/// `URLProtocol` içinde `httpBody` NİL geliyor — URLSession gövdeyi akışa
/// çeviriyor. Bu tuzağa düşen bir test gövdeyi hiç okumadan "boş" sanır ve
/// sözleşme iddiası sessizce geçerdi.
func sozlesmeGovde(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }

    stream.open()
    defer { stream.close() }

    var data = Data()
    let size = 16_384
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
    defer { buffer.deallocate() }

    while stream.hasBytesAvailable {
        let read = stream.read(buffer, maxLength: size)
        if read <= 0 { break }
        data.append(buffer, count: read)
    }
    return data
}

// MARK: - Multipart

struct SozlesmeMultipartAlan: Sendable {
    let name: String
    let filename: String?
    let contentType: String?
    let content: Data

    var text: String { String(decoding: content, as: UTF8.self) }
}

/// Sunucunun göreceği biçimde multipart gövdeyi alanlarına ayırır.
///
/// İstemcinin kendi `multipartBody` kurucusunu kullanmıyor: kurucuyu
/// tekrar eden bir test, kurucunun hatasını da tekrar ederdi.
enum SozlesmeMultipart {

    static func boundary(fromContentType value: String?) -> String? {
        guard let value, let range = value.range(of: "boundary=") else { return nil }
        let boundary = String(value[range.upperBound...])
        return boundary.isEmpty ? nil : boundary
    }

    static func parse(_ body: Data, boundary: String) -> [SozlesmeMultipartAlan] {
        let delimiter = Data("--\(boundary)".utf8)
        let crlf = Data("\r\n".utf8)
        let headerSeparator = Data("\r\n\r\n".utf8)

        // Ayraçların gövdedeki yerleri; ardışık iki ayraç arası bir alan.
        var marks: [Range<Data.Index>] = []
        var cursor = body.startIndex
        while cursor < body.endIndex,
              let found = body.range(of: delimiter, in: cursor..<body.endIndex) {
            marks.append(found)
            cursor = found.upperBound
        }

        var fields: [SozlesmeMultipartAlan] = []
        for (position, mark) in marks.enumerated() where position + 1 < marks.count {
            var segment = body.subdata(in: mark.upperBound..<marks[position + 1].lowerBound)

            // Alan "\r\n" ile başlar, "\r\n" ile biter (ayraçtan önceki satır sonu).
            guard segment.starts(with: crlf) else { continue }
            segment = segment.subdata(in: 2..<segment.count)
            if segment.count >= 2, segment.subdata(in: (segment.count - 2)..<segment.count) == crlf {
                segment = segment.subdata(in: 0..<(segment.count - 2))
            }

            guard let headerEnd = segment.range(of: headerSeparator) else { continue }
            let headerText = String(decoding: segment.subdata(in: 0..<headerEnd.lowerBound), as: UTF8.self)
            let content = segment.subdata(in: headerEnd.upperBound..<segment.count)

            var name: String?
            var filename: String?
            var contentType: String?
            for line in headerText.components(separatedBy: "\r\n") {
                let lowered = line.lowercased()
                if lowered.hasPrefix("content-disposition:") {
                    // "; name=" ile aranıyor: çıplak `name="` aynı zamanda
                    // `filename="` içinde de geçiyor.
                    name = quoted(after: "; name=\"", in: line)
                    filename = quoted(after: "; filename=\"", in: line)
                } else if lowered.hasPrefix("content-type:"), let colon = line.firstIndex(of: ":") {
                    contentType = String(line[line.index(after: colon)...])
                        .trimmingCharacters(in: .whitespaces)
                }
            }

            guard let name else { continue }
            fields.append(SozlesmeMultipartAlan(
                name: name,
                filename: filename,
                contentType: contentType,
                content: content
            ))
        }
        return fields
    }

    private static func quoted(after marker: String, in line: String) -> String? {
        guard let start = line.range(of: marker) else { return nil }
        let rest = line[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}

// MARK: - Dosya

/// Teste özgü geçici dizin; test sonunda silinmeli.
func sozlesmeGeciciDizin() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("aura-sozlesme-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
