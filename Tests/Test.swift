import Foundation
@main struct Tests {
    static func checkColumnSearch() throws {
        let json = """
        [
            {"key":"DEMO-127","summary":"Проверить сборку для macOS"},
            {"key":"OPS-12","summary":"Проверить отчёт"},
            {"key":"DEMO-108","summary":"Сборка C++"}
        ]
        """
        let issues = try JSONDecoder().decode([Issue].self, from: Data(json.utf8))
        let snapshot = Snapshot(issues: issues, total: 40, time: Date())
        precondition(snapshot.issues(matching: "12").map(\.key) == ["DEMO-127", "OPS-12"])
        precondition(snapshot.issues(matching: " СБОРК  demo ").map(\.key) == ["DEMO-127", "DEMO-108"])
        precondition(snapshot.issues(matching: "c++").map(\.key) == ["DEMO-108"])
        precondition(snapshot.issues(matching: "ops сборка").isEmpty)
        precondition(snapshot.issues(matching: " \t\n").map(\.key) == issues.map(\.key))
        print("Column search OK")
    }

    static func checkAppearance() throws {
        var old = Preferences()
        old.interval = 120
        old.opacity = 0.2
        old.spaces = false
        let saved = try JSONEncoder().encode(old)
        var restored = try JSONDecoder().decode(Preferences.self, from: saved)
        precondition(restored.useGlass && restored.columns == old.columns)
        restored.useGlass = false
        let classic = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(restored))
        precondition(!classic.useGlass && classic.columns == old.columns)
        precondition(classic.interval == 120 && classic.opacity == 0.2 && !classic.spaces)
        print("Appearance and existing preferences OK")
    }

    static func main() async throws {
        try checkAppearance()
        try checkColumnSearch()
        func check(_ input: String, _ key: String, _ value: String) throws {
            let object = try JSONSerialization.jsonObject(with: Search(input).body) as! [String: Any]
            precondition(String(describing: object[key]!) == value)
        }
        try check("https://tracker.yandex.ru/issues/?_q=Assignee%3A+me%28%29&_g=foo","query","Assignee: me()")
        try check("?_q=Summary%3A%22C%2B%2B%22","query","Summary:\"C++\"")
        try check("https://tracker.yandex.ru/issues?_f=123","filterId","123")
        try check("42","filterId","42")
        try check("Status: open","query","Status: open")
        for bad in ["","https://example.org/?q=abc","?_f=xyz","?_f=4&_q=xyz","?_view=list","{bad}"] {
            precondition((try? Search(bad)) == nil)
        }
        let list = #"?_view=list&_o=priority%2BDESC&_f=priority%2Btype%2Bkey%2Bsummary%2Bassignee%2Bstatus%2Bresolution%2Bupdated%2Bparent&_ff=queue%2Bassignee%2Bstatus&_ganttSettings=%7B"showAssignee"%3Atrue%2C"showSummary"%3Atrue%7D&_ganttFields=%5B"priority"%2C"type"%2C"summary"%5D&finished="any()"&assignee=%5B"1234567890123456"%5D&status=%5B"open"%5D&_newUi=1"#
        for prefix in ["", "https://tracker.yandex.ru/issues/"] {
            let search = try Search(prefix + list)
            let json = try JSONSerialization.jsonObject(with: search.body) as! [String: Any]
            let filter = json["filter"] as! [String: [String]]
            precondition(filter == ["assignee":["1234567890123456"], "status":["open"]])
            precondition(json["order"] as? String == "-priority")
        }
        try check("?_q=Status%3A+open&_f=key%2Bpriority","query","Status: open")
        try check("_o=updated+ASC&status=open","order","+updatedAt")
        let multi = try Search("?status=%5B%22open%22%2C%22return%22%5D&queue=DEV&queue=OPS")
        let obj = try JSONSerialization.jsonObject(with: multi.body) as! [String:Any]
        precondition(obj["filter"] as? [String:[String]] == ["status":["open","return"],"queue":["DEV","OPS"]])
        for badLink in ["?_view=list&_f=status%2Bkey&finished=%22any()%22", "?status=%5B", "?_q=abc&status=open", "?_o=priority%2BDESC", "?status=%xy", "?access_token=secret"] {
            precondition((try? Search(badLink)) == nil)
        }
        let query2 = try Search(#"{"assignee":{"$eq":{"$me":[]}}}"#)
        precondition(query2.label.contains("2.0"))
        print("URL, text, ID, JSON, error checks OK")
        for invalid in [#"{"filterId":true}"#, #"{"filterId":0}"#, #"{"filterId":1.5}"#,
                        #"{"query":""}"#, #"{"query2":{}}"#, #"{"query":"a","filterId":1}"#,
                        "0", "-1", "?q=a#access_token=dummy", "?q=a&refresh_token=dummy"] {
            precondition((try? Search(invalid)) == nil)
        }
        try check(#"{"query":"0"}"#, "query", "0")
        try check(#"{"filterId":123}"#, "filterId", "123")
        try check("?q=C%2B%2B%23test#extra", "query", "C++#test")
        try check("Summary: #test", "query", "Summary: #test")
        try await Regression.run()
        if CommandLine.arguments.contains("--live") {
            let env = ProcessInfo.processInfo.environment
            let api = Tracker(connection: Connection(org: env["TRACKER_ORG_ID"]!, token: env["TRACKER_TOKEN"]!))
            _ = try await api.verify()
            for col in Column.initial() {
                let snapshot = try await api.load(Search(col.source),limit:50)
                print(col.name, snapshot.issues.count, snapshot.total ?? -1)
            }
            let result = try await api.load(query2,limit:55)
            print("query2",result.issues.count,result.total ?? -1)
        }
    }
}
