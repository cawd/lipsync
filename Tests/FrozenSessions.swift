import Foundation

/// Sessions recorded from released builds. Never edit or regenerate an
/// entry. When a release changes the wire, add a new one beside these.
/// The keys below exist only for these recordings.
enum FrozenSessions {
    static let macKey = Data(repeating: 1, count: 32)
    static let phoneKey = Data(repeating: 2, count: 32)
    static let credential = Data(repeating: 7, count: 32)
    static let pixels = Data(repeating: 0x55, count: 15488)

    enum Record {
        case mac(String), phone(String)
        /// Header and encrypted sample fields, then the authentication tag.
        /// The pixels in between are always `pixels`.
        case sample(String, String)
    }

    /// Version 1, before negotiation. Recorded from commit 8ce74dc.
    static let v1: [Record] = [
        .phone("TFNSMSwAAABMU1Jlc3VtZTEBAADOjTrRzLYz7HtwwXgUpcduzQKWhQUNNEdFugWHDlh9WQ=="),
        .mac("TFNSMUsAAABMU1JlcGx5MQEAAKTgkpK2UcJ4uXcsVp9fqbsT2Qa0araMnfncK0QJ+KIJlnM2QDhEDN9uE5rGjb8qBy2Ua4dM3nDH/O+JGLCZYY0="),
        .phone("TFNSMUMAAABMU0FwcHJvdmUxeU7odovdF6m/5F9VJewk03kOx1CAnhd73L1oD8KtOGAAAAAAAAAAAI2DKK4grrzwRzwKT10sbmHN"),
        .mac("TFNSMRkAAAAAAAAAAAAAAIv+0jGpz+3mV2j5sf5YyUbw"),
        .phone("TFNSMS8AAAABAAAAAAAAACdtOc49a10IJVc5Tms8T6xH7dI/gdbnblXBcioBl8Roci8i89u4tw=="),
        .phone("TFNSMRkAAAACAAAAAAAAALN8tcO2AQYXNDybB/3WYBoq"),
        .mac("TFNSMSIAAAABAAAAAAAAAOgFe3+QQ7iw0huY/7sONIMlcSKZa0wOEMwB"),
        .phone("TFNSMSEAAAADAAAAAAAAAGDm41BZqAv5dl44JejQRtarI67lnoXHeqs="),
        .phone("TFNSMSEAAAAEAAAAAAAAALVlTZOI/v1PcY/vZsmsq0sMR4ZWzD4mEVc="),
        .sample("TFNSMbM8AAAFAAAAAAAAAMyUaLSB2mQkDNmro0noD6j6EDxdUfM1Xvk5GQ==", "3P4lWB0GGAtdTpOv6H0lVA=="),
        .phone("TFNSMS8AAAAGAAAAAAAAAMYZFGlb1lJ3edAXjbjGigY4RsipD+qYDQGPxheBc/wi74NNCeAkKQ=="),
        .phone("TFNSMSEAAAAHAAAAAAAAAD+CDh24umKBvOiER9hIK5yAKIDJ0FHJGrc="),
        .sample("TFNSMbM8AAAIAAAAAAAAAKwXw/aJsZ6Vrd0qQPZdRoIxMyByndjyvnzHhQ==", "Yf/TcuinXQYvwtrmWEifqg=="),
        .mac("TFNSMSEAAAACAAAAAAAAAAVIpvkSohn7BtLhvQdwhGKFvRdzqwQZcko="),
        .mac("TFNSMScAAAADAAAAAAAAAL5ig3vJTlJyF0+7gsfe0FRhpNLJ7Pufvv81dK/71Vc="),
        .mac("TFNSMRoAAAAEAAAAAAAAAC4VNcnxt+iXtTM1hjifZXfa8A=="),
        .phone("TFNSMSsAAAAJAAAAAAAAADDM39n/t2wnJ64luWJBb4DM4kPmVc4aajCVfsLBG5Uhepbn"),
        .mac("TFNSMRoAAAAFAAAAAAAAAMfcUeNoIbkZkhuelqmwHCfMNQ=="),
        .mac("TFNSMSEAAAAGAAAAAAAAABqS7Wqv2agyONp/ILmnpRd8Pzn15ECR07A="),
        .phone("TFNSMSEAAAAKAAAAAAAAADxdtXqdGptTMHy2ACjGfom64GbAy+9/LSg="),
        .mac("TFNSMScAAAAHAAAAAAAAAKMsKNa+C+h4xcFODjC5GgIza0m8B0RZY6DtavYjEps="),
        .mac("TFNSMS4AAAAIAAAAAAAAAJxCZ9J+WA/1LGiumYLhtndoRtzKuQ71fbq8AmeMUtET/t/T/FQP"),
        .mac("TFNSMRkAAAAJAAAAAAAAAKZ/ffz2ahtS+J5iLevLB9tX"),
        .mac("TFNSMSIAAAAKAAAAAAAAANvCHNO28n0FfkMCt1qBzcWbxFSgFxItTE+t"),
        .phone("TFNSMSEAAAALAAAAAAAAAF7dgpfTPoIzs32Ka3mou7It54SCfPPxyqc="),
        .mac("TFNSMSIAAAALAAAAAAAAAA8jtwJ9sLks7Rv8JwZBM7AHx6hdtr3oPxRy"),
        .mac("TFNSMRkAAAAMAAAAAAAAALvdvcscF71C6RMJVitepr11"),
    ]

    static let v1Pairing: [Record] = [
        .mac("TFNSMSMAAAABAACk4JKStlHCeLl3LFafX6m7E9kGtGq2jJ353CtECfiiCQ=="),
        .phone("TFNSMSMAAAABAADOjTrRzLYz7HtwwXgUpcduzQKWhQUNNEdFugWHDlh9WQ=="),
        .phone("TFNSMRkAAAAAAAAAAAAAAI2DKK4grrzwRzwKT10sbmHN"),
    ]
    static let v1Code = "18773450"
    static let v1Credential = "fiWB1Se75lYEGLDZ3VTaORBngZjUz9Y1ORfg9L7HkCg="

    /// Version 2, the first with negotiation.
    static let v2: [Record] = [
        .phone("TFNSMSwAAABMU1Jlc3VtZTEBAADOjTrRzLYz7HtwwXgUpcduzQKWhQUNNEdFugWHDlh92Q=="),
        .mac("TFNSMUsAAABMU1JlcGx5MQEAAKTgkpK2UcJ4uXcsVp9fqbsT2Qa0araMnfncK0QJ+KKJxeJhr1zq14pm/531zRcTLocrct24xG8PZuELL/H94hU="),
        .phone("TFNSMUMAAABMU0FwcHJvdmUxwWSi23nt48kLYi79UF0cp7DLrde0dpUCVoMFgkTyo0QAAAAAAAAAAJwx6yMKeu5l+R09YcANS+50"),
        .mac("TFNSMYwAAAAAAAAAAAAAALhC2SHbiZDOL5x3kpWAWbHTD4nHTw5HEMYqjN+5iZ58eVMLRIZDxb5YJPuSUPhhU01scK0NLuG3xgBm/Eh3qeRNoe5hwMEqwXAyuosonxMBhvxfW5K2VL134icEhf3icYqWiNKC+p/Nk0BIp0pxo/YQkDLgku0ntVlTcVPeu4SPiYg9uw=="),
        .phone("TFNSMYoAAAABAAAAAAAAADLm6vWd5iwGeDr4ruuwOVtmDuqBcDliF3ccum8I6iixakD0+ySB6fzrfaN9U5oHsyOTQG8KAfFi+zF1dPONHmH0fHuunE0fBhJSetk320BjETw26EOFgSdvzION9lMyFeL1onGBUrkj5eefSEnt9FYvMIPWuue23qUAE6LWArWzWic="),
        .mac("TFNSMXAAAAABAAAAAAAAAHxGhk/HUnR383d9St4fBD0YHugO43UdlreqhRfWz/oGA8vk4WevM/sGl0wACRmXw123LioCN26Cs6dsQX9Mq0gJlY9N3gEHsa6OHaEhRzzq1DPxgvLpiy/3yJwtZU4hlHVncNI4fZYB"),
        .mac("TFNSMRkAAAACAAAAAAAAAJj9rM77sm+kjFHAFP1WhVBM"),
        .phone("TFNSMS8AAAACAAAAAAAAAGR23sh7cVEYkx3zW5ewSISRforcRN9oHKXuJKULH5bKPqG/138xdg=="),
        .phone("TFNSMRkAAAADAAAAAAAAAP70p2ca7l5cGDeLMhCJFf94"),
        .mac("TFNSMSIAAAADAAAAAAAAAOxwNQR+NsI8zV+dQfyTofmNxkOXMzgiOj0z"),
        .phone("TFNSMSEAAAAEAAAAAAAAAErlQziQ1hHtK1AtR04EHrZDeDaLTFdmUH4="),
        .sample("TFNSMbM8AAAFAAAAAAAAAC/1D8SMZHyQzYXY7/c3C6GmaFqynhNJ2N1T9g==", "tcegHbGyHhPzTAJpnm/xaA=="),
        .phone("TFNSMS8AAAAGAAAAAAAAAPDHqlEvViq24vGTYgx/AUbv8L9QTUfZ0YRt1isHy4kx/iPFCPSYRw=="),
        .phone("TFNSMSEAAAAHAAAAAAAAAKpQqQo1A1y2E1zgZrTXP7UNCPgiHDqyK18="),
        .sample("TFNSMbM8AAAIAAAAAAAAAI5aon00zQjjVbHrSsYee6/7/9y3RvIdvhbrzw==", "jFhwjqq0HU5UAhZZkVlGTg=="),
        .mac("TFNSMSEAAAAEAAAAAAAAANkru474PhZZDw53CmUq2kwe7T8ZH/zH8pE="),
        .mac("TFNSMScAAAAFAAAAAAAAAFQEFzaO5CEVci61yq1Y6wF8WOz8auJlUCbXTMNRehk="),
        .mac("TFNSMRoAAAAGAAAAAAAAAKmpxA1gqxLxgZUapbg8tmsbLA=="),
        .phone("TFNSMSsAAAAJAAAAAAAAAG4O5J1PV2/6Zf0zmtDGCaRGq0uEeLg4nihANaUyvWegX1eG"),
        .mac("TFNSMRoAAAAHAAAAAAAAAN45hnKUwHK0U8k/2GF03ouysA=="),
        .mac("TFNSMSEAAAAIAAAAAAAAANJM9mnkuTvIIe6CCYQLBu+rJCsworQgvzQ="),
        .phone("TFNSMSEAAAAKAAAAAAAAACS1oa83+sZz5zUqK5qUjqMPaApdVwwCR4Q="),
        .mac("TFNSMScAAAAJAAAAAAAAABZVJMXvAkgQ7m269kP7dG+A8w0zygRAqbbjG/T6tps="),
        .mac("TFNSMS4AAAAKAAAAAAAAAMo81D2zEa3d9Rx6F7bpx9eHsdTNdF4NRH+sTgLkZEsLAsVOnWgh"),
        .mac("TFNSMRkAAAALAAAAAAAAAGRRAD+qXopvpEPIuU5eqH6c"),
        .mac("TFNSMSIAAAAMAAAAAAAAACT9/DUrnmJYPMomUDouFtJlWO+5jsJ7+0zJ"),
        .phone("TFNSMSEAAAALAAAAAAAAAPsl5oCPf0SY2IPuwF6gsINr+o9McFBR2ME="),
        .mac("TFNSMSIAAAANAAAAAAAAAHnxK2wrZu3mPHNtQj1/4B/92uz00PLqQkEJ"),
        .mac("TFNSMRkAAAAOAAAAAAAAACSJ0SMNstywr+OvgWBTje8b"),
    ]

    /// A version 2 iPhone meeting a future Mac that no longer accepts it.
    static let v2Refused: [Record] = [
        .mac("TFNSMSMAAAABAACk4JKStlHCeLl3LFafX6m7E9kGtGq2jJ353CtECfiiiQ=="),
        .phone("TFNSMSMAAAABAADOjTrRzLYz7HtwwXgUpcduzQKWhQUNNEdFugWHDlh92Q=="),
        .phone("TFNSMRkAAAAAAAAAAAAAAJwx6yMKeu5l+R09YcANS+50"),
        .mac("TFNSMbQAAAAAAAAAAAAAALhC2SHbiZDOL5x3kpWAWbHRD4nHTw5HGN8hgtH4i494eFQcZ69e2rJNI6qKMZIOIkMoc6kYL+ag0FF+nTE2oP9NvfJxjel1wTF5p4cxnhc5hP0Ob9H6G+4qp2gEmM/md5yqtfCC+oyJxUJdpgM34/lC2nOzsw7zP649/5PY8amJCBfG78GqgLwIUBoGy1v61bZUfz0Q7r8KNMuN8wIQjuiSJz+AXSEbuBZNxY4="),
        .phone("TFNSMYoAAAABAAAAAAAAADLm6vWd5iwGeDr4ruuwOVtmDuqBcDliF3ccum8I6iixakD0+ySB6fzrfaN9U5oHsyOTQG8KAfFi+zF1dPONHmH0fHuunE0fBhJSetk320BjETw26EOFgSdvzION9lMyFeL1onGBUrkj5eefSEnt9FYvMIPWuue23qUAE6LWArWzWic="),
    ]
}

extension FrozenSessions {
    /// Version 2 with the script channel.
    static let channelMacOffer = #"{"appVersion":"1.1.0 (2)","captureFormats":[1],"features":["continuous","settings","jsChannel","js.example"],"minimumVersion":1,"version":2}"#
    static let channelPhoneOffer = #"{"appVersion":"1.1 (2)","captureFormats":[1],"features":["continuous","settings","jsChannel","js.example"],"minimumVersion":1,"version":2}"#
    static let channel: [Record] = [
        .phone("TFNSMSwAAABMU1Jlc3VtZTEBAADOjTrRzLYz7HtwwXgUpcduzQKWhQUNNEdFugWHDlh92Q=="),
        .mac("TFNSMUsAAABMU1JlcGx5MQEAAKTgkpK2UcJ4uXcsVp9fqbsT2Qa0araMnfncK0QJ+KKJxeJhr1zq14pm/531zRcTLocrct24xG8PZuELL/H94hU="),
        .phone("TFNSMUMAAABMU0FwcHJvdmUxwWSi23nt48kLYi79UF0cp7DLrde0dpUCVoMFgkTyo0QAAAAAAAAAAJwx6yMKeu5l+R09YcANS+50"),
        .mac("TFNSMaUAAAAAAAAAAAAAALhC2SHbiZDOL5x3kpWAWbHTD4jHTw5HE8YqjN+5iZ58eVMLRIZDxb5YJPuSUPhhU01scK0NLuG3xgBm/Eh3qeRNoe5hwMEqwXAyuosonxMBhvxfKpz+Spdx6iQfjcelL9uVlJLFuM+MwVpI92Q07vVbxGnwpxPVNrlg9ZPb/PLIVBrZ7oPp2eNWQhAEhj1DGjrqEeTm1uRw/IsObPA="),
        .phone("TFNSMaMAAAABAAAAAAAAADLm6vWd5iwGeDr4ruuwOVtmDuuBcDpiF3ccum8I6iixakD0+ySB6fzrfaN9U5oHsyOTQG8KAfFi+zF1dPONHmH0fHuunE0fBhJSetk320BjEU04oF2vhy9s14u3sQ1jFv615TPRE+s55bexDQTuvwJ0ICfYoqP6MZB9NFBrXEL0bmjcKikWJ2JfitDou9qmfsuGkZOkeHkweEMG"),
        .mac("TFNSMRkAAAABAAAAAAAAAPRdoSBzEdHP7m3JV2s69MND"),
        .mac("TFNSMUEAAAACAAAAAAAAAFgXy5BP60KrToCinvRmCgOFWDvVqnGjeWuVxAwdC9fWTXlEU6IiBzE75mckIxoG3f+OkwROtkbusg=="),
        .mac("TFNSMTkAAAADAAAAAAAAACVbNQR+N8I+zSQ1oI+RtEpkuswNiCgMbCbxKGs24CNakckZ970qWozhNieACyo7RT0="),
        .mac("TFNSMSIAAAAEAAAAAAAAANIru474PhZZDzRBrQBAAQ9qDEHZWLh9dJOF"),
        .phone("TFNSMU0AAAACAAAAAAAAAKB33sh7cVFA02XRL/jAIeezRKi5PL4FtBYRFleONpOw10BwLf98ZHrN7RuyshYyAzLy7GT1S06G4b/bmPs+BiwfN9abYg=="),
        .phone("TFNSMRwAAAADAAAAAAAAADAlTJnbG2H3/GKvveMtk5jXokbw"),
        .mac("TFNSMRoAAAAFAAAAAAAAAKAqiTGdXllGUSzVHre6lNDPCA=="),
        .phone("TFNSMSEAAAAEAAAAAAAAAF/lQziQ1hHtK/s/smB9kbnFmHSIx3J7smw="),
    ]
}
