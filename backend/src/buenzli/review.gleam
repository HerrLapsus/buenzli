pub type Severity {
  Info
  Nit
  Warning
  Blocker
}

pub type Finding {
  Finding(file: String, line: Int, severity: Severity, message: String)
}

pub fn severity_label(severity: Severity) -> String {
  case severity {
    Info -> "info"
    Nit -> "nit"
    Warning -> "warning"
    Blocker -> "blocker"
  }
}

pub fn is_blocking(finding: Finding) -> Bool {
  case finding.severity {
    Blocker -> True
    Info | Nit | Warning -> False
  }
}
