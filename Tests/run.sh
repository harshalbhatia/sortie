#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/sortie-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT
compile() {
    xcrun swiftc -target arm64-apple-macos26.0 -module-cache-path "$work/cache" -DRULES_ONLY_RELEASE "$@"
}
compile Store.swift Tests/StoreTests.swift -o "$work/store"
"$work/store"
compile Classifier.swift Tests/ClassifierTests.swift -o "$work/evidence"
"$work/evidence"
compile Classifier.swift LocalFolder.swift DuplicateComparator.swift Tests/ScannerTests.swift -o "$work/scanner"
"$work/scanner"
compile Classifier.swift LocalFolder.swift DuplicateComparator.swift Store.swift RuleEngine.swift FolderToolsModel.swift \
    OrganizerModel.swift OrganizerCommands.swift Tests/WorkflowTests.swift -o "$work/workflow"
"$work/workflow"
"$work/workflow" -disableBareLetters YES
# ScopedBookmarksAgent and filecoordinationd must be available to this process.
compile Classifier.swift LocalFolder.swift DuplicateComparator.swift Store.swift FinderExecutor.swift SmartPolicy.swift \
    FinderSuggestions.swift FinderDocumentEvidence.swift FinderFilingHistory.swift SmartOrganize.swift Tests/SmartOrganizeTests.swift -o "$work/smart"
"$work/smart"
compile -DFINDER_EXECUTOR_TESTING Classifier.swift LocalFolder.swift DuplicateComparator.swift FinderExecutor.swift \
    Tests/FinderExecutorTests.swift -o "$work/finder-executor"
"$work/finder-executor"
compile -DFINDER_EXECUTOR_TESTING Classifier.swift LocalFolder.swift DuplicateComparator.swift Store.swift Finder*.swift \
    SmartPolicy.swift SmartOrganize.swift SmartFilingView.swift Tests/FinderModelTests.swift Tests/FilingHistoryTests.swift -o "$work/finder-model"
"$work/finder-model"
compile Classifier.swift LocalFolder.swift DuplicateComparator.swift Store.swift Finder*.swift \
    SmartPolicy.swift SmartOrganize.swift SmartFilingView.swift Tests/FinderReviewKeys.swift Tests/FinderRestoreSheetKeys.swift -o "$work/review-keys"
"$work/review-keys"
compile Classifier.swift LocalFolder.swift DuplicateComparator.swift Store.swift Finder*.swift \
    SmartPolicy.swift SmartOrganize.swift SmartFilingView.swift Tests/FinderQualityTests.swift -o "$work/quality"
"$work/quality"
