import AmaiCore
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AmaiMemory
@testable import AmaiMemoryUI

@Suite("MarkdownBlock")
struct MarkdownBlockTests {
    @Test("native parsing yields headings, nested and ordered lists, quotes; HTML comments are hidden")
    func blocks() {
        let blocks = MarkdownBlock.parse("""
        # 标题

        正文 **加粗**。

        ## 小节
        - 一
          - 嵌套
        1. 有序

        <!-- amai:memory:begin · x -->
        > 引用
        """)
        #expect(blocks.map(\.kind) == [
            .heading(1), .paragraph, .heading(2),
            .listItem(marker: "•", depth: 1), .listItem(marker: "•", depth: 2), .listItem(marker: "1.", depth: 1),
            .quote,
        ])
        #expect(!blocks.contains { String($0.text.characters).contains("amai:memory") })
    }
}
