import Foundation

/// Checks of the person search under the meeting list (2026-12-14). Names here are made up.
extension SelfTest {
    static func meetingPeopleRules() {
        typealias P = MeetingPeople
        // Typed words against name words.
        check(P.wordMatches("hra", "hrabec") && P.wordMatches("pa", "pavlina"), "people: a name is found while typing")
        check(P.wordMatches("pavliny", "pavlina") && P.wordMatches("hrabcem", "hrabec") && P.wordMatches("davidem", "david")
              && P.wordMatches("beskou", "beska") && P.wordMatches("vrbovou", "vrbova") && P.wordMatches("jiriho", "jiri"),
              "people: Czech forms of a name match")
        check(P.wordMatches("janem", "jan") && P.wordMatches("malou", "mala") && P.wordMatches("evou", "eva")
              && P.wordMatches("evy", "eva") && P.wordMatches("malemu", "maly") && P.wordMatches("lence", "lenka"),
              "people: short names and their forms")
        check(P.wordMatches("pavlem", "pavel") && P.wordMatches("pavlovi", "pavel") && P.wordMatches("markem", "marek")
              && P.wordMatches("hajka", "hajek") && P.wordMatches("nemce", "nemec") && P.wordMatches("karlem", "karel"),
              "people: names that drop their e when declined")
        check(!P.wordMatches("jana", "jan") && !P.wordMatches("petra", "petr") && !P.wordMatches("martina", "martin")
              && !P.wordMatches("novakova", "novak") && !P.wordMatches("hajkova", "hajek"),
              "people: a woman's name or surname is not the man's")
        check(!P.wordMatches("petrol", "petr") && !P.wordMatches("evropa", "eva"), "people: a word that only starts like a name")
        check(!P.wordMatches("kampan", "kamila") && !P.wordMatches("kampan", "kamil") && !P.wordMatches("marketing", "martin")
              && !P.wordMatches("h", "hrabec") && !P.wordMatches("davidovi", "dalibor"),
              "people: a topic word sharing a few letters is no name")

        // Whole queries against names.
        check(P.matches("Pavlíny", name: "Pavlína Malá") && P.matches("malou", name: "Pavlína Malá")
              && P.matches("pavlina mala", name: "Pavlína Malá") && P.matches("Malá Pavlína", name: "Pavlína Malá"),
              "people: any word, any order, any form, diacritics ignored")
        check(P.matches("Malá, Pavlína", name: "Pavlína Malá"), "people: Outlook's \"Surname, Firstname\" matches")
        check(!P.matches("schůzka s Pavlínou", name: "Pavlína Malá") && !P.matches("", name: "Pavlína Malá")
              && !P.matches("Pavlína Pavlína", name: "Pavlína Malá"),
              "people: other words, nothing typed or one word used twice is no match")
        check(!P.matches("kampaň", name: "Kamila Nová"), "people: a topic is not a person")

        // Who belongs to a meeting.
        let owner = "Tereza Testová"
        let people = P.people(speakers: ["Já", "Host 1", "Osoba 2", "Pavlína Malá", "Ostatní"],
                              participants: ["Malá, Pavlína", "Testová, Tereza", "Adam Dlouhý", "pavlína malá"],
                              title: "Plán kampaní – Ondřej Krátký", known: ["Ondřej Krátký", "Eva Ta"], owner: owner)
        check(people == ["Pavlína Malá", "Adam Dlouhý", "Ondřej Krátký"],
              "people: named speakers, participants and title names once each, without the user or generic labels (\(people))")
        check(P.people(speakers: [], participants: [], title: "Krátký Ondřej 1:1", known: ["Ondřej Krátký"], owner: owner)
              == ["Ondřej Krátký"], "people: a title naming someone surname first")
        check(P.people(speakers: [], participants: [], title: "Porada – Jan Horák", known: ["Jan Hora"], owner: owner).isEmpty
              && P.people(speakers: [], participants: [], title: "Porada – Jan Hora", known: ["Jan Hora"], owner: owner) == ["Jan Hora"],
              "people: a name in the title counts word for word")
        check(P.namesExactly("pavlína", name: "Pavlína Malá") && P.namesExactly("Malá Pavlína", name: "Pavlína Malá")
              && P.namesExactly("Pavlina Mala", name: "Pavlina (Guest) Mala")
              && !P.namesExactly("Pavlíny", name: "Pavlína Malá") && !P.namesExactly("nové", name: "Eva Nová")
              && !P.namesExactly("", name: "Eva Nová"),
              "people: Enter narrows to a person only for the name itself")
        check(P.people(speakers: [], participants: [], title: "Ondřejova kampaň", known: ["Ondřej Krátký", "Ondřej"],
                       owner: owner).isEmpty, "people: a title with a first name alone names nobody")
        check(P.samePerson("Pavlina (Guest) Mala", "Pavlína Malá") && P.samePerson("Adam Dlouhý (External)", "Dlouhý, Adam")
              && P.directory([(nil, ["Pavlina Guest Mala"]), (nil, ["Pavlina Guest Mala"]), (nil, ["Pavlína Malá"])])
                .map(\.name) == ["Pavlína Malá"],
              "people: a Teams guest is the same person, shown without the mark")
        check(P.samePerson("Bílý, Roman", "roman bily") && !P.samePerson("Roman Bílý", "Roman") && !P.samePerson("", ""),
              "people: one person whatever the order and spelling")

        // The directory over all meetings.
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let directory = P.directory([
            (day, ["Pavlína Malá", "Adam Dlouhý"]),
            (day.addingTimeInterval(86_400), ["Malá, Pavlína", "Pavlína Malá"]),
            (day.addingTimeInterval(2 * 86_400), ["Pavlína Malá", "Eva Ta"]),
            (nil, ["Eva Ta"])
        ])
        check(directory.map(\.name) == ["Pavlína Malá", "Eva Ta", "Adam Dlouhý"]
              && directory.map(\.meetings) == [3, 2, 1],
              "people: most meetings first, a meeting counted once per person, the usual spelling shown")
        check(directory.first?.last == day.addingTimeInterval(2 * 86_400), "people: the last meeting of each person")
        check(P.matching("Malou", in: directory).map(\.name) == ["Pavlína Malá"] && P.matching("kampaň", in: directory).isEmpty,
              "people: chips for a typed name, none for a topic")
        check(P.matching("a", in: directory).isEmpty, "people: one letter suggests nobody")
    }
}
