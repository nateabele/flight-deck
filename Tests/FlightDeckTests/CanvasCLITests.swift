import XCTest
import FleetKit

final class CanvasCLITests: XCTestCase {
    func testParserSeparatesCanvasFromPeerAndDoesNotAcceptLeases() throws {
        let parsed=try CLIArguments.parse(["canvas","create","--session","self"])
        guard case .canvas(let command)=parsed.command else { return XCTFail("not canvas") }
        XCTAssertEqual(command.operation,"create"); XCTAssertEqual(command.session,"self")
        for verb in ["open","read","export","status","stream"] {
            guard case .canvas(let c)=try CLIArguments.parse(["canvas",verb,"canvas-id"]).command else { return XCTFail("not canvas") }
            XCTAssertEqual(c.canvasId,"canvas-id")
        }
        XCTAssertThrowsError(try CLIArguments.parse(["canvas","apply","id","{}","--lease","mine"]))
        XCTAssertThrowsError(try CLIArguments.parse(["canvas","stream"]))
        XCTAssertThrowsError(try CLIArguments.parse(["canvas","unknown"]))
    }
    func testLineReaderRejectsIncompleteMalformedOversizedAndPreservesUnicode() throws {
        func reader(_ text:String)->CanvasLineReader { var data=Data(text.utf8);return CanvasLineReader{let chunk=Data(data.prefix(4096));data.removeFirst(chunk.count);return chunk} }
        XCTAssertThrowsError(try reader("{}").next())
        XCTAssertThrowsError(try reader("{bad}\n").next())
        XCTAssertThrowsError(try reader(String(repeating:"x",count:CanvasLineReader.limit+1)+"\n").next())
        let exact=#"{"é":1,"e\u0301":2}"#
        let lines=reader(exact+"\n{}\n")
        XCTAssertEqual(try lines.next(),exact);XCTAssertEqual(try lines.next(),"{}");XCTAssertNil(try lines.next())
    }
    func testStreamBackpressureOneRequestPerDurableAckAndStopsOnRefusal() {
        let done=expectation(description:"stream stopped")
        var input=Data("{}\n{}\n".utf8), reads=0, sent=0
        var replies:[Int:(ServerFrame)->Void]=[:]
        let reader=CanvasLineReader { reads += 1;let copy=input;input=Data();return copy }
        let command=CanvasCommand(operation:"stream",canvasId:"canvas",session:nil,json:nil)
        let first=expectation(description:"first request")
        let second=expectation(description:"second request")
        let runner=CanvasCommandRunner(command:command,session:nil,hooks:CanvasRunnerHooks(
            send:{ request in sent += 1;if sent == 1 {first.fulfill()} else {second.fulfill()};return sent },
            expect:{replies[$0]=$1},out:{_ in},err:{_ in},finish:{code in XCTAssertEqual(code,1);done.fulfill()},
            schedule:{delay,work in if delay == 0 {DispatchQueue.main.async(execute:work)}}),reader:reader)
        runner.start();wait(for:[first],timeout:3)
        XCTAssertEqual(sent,1);XCTAssertEqual(reads,1)
        replies[1]?(.canvas(cid:1,json:#"{"lastSeq":1,"revision":"r1"}"#))
        wait(for:[second],timeout:3)
        XCTAssertEqual(sent,2);XCTAssertEqual(reads,1)
        replies[2]?(.err(cid:2,code:"engine_not_ready",message:"retry"))
        wait(for:[done],timeout:3)
        XCTAssertEqual(sent,2)
    }
}
