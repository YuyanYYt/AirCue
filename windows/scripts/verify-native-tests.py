#!/usr/bin/env python3
"""Require the configured native load gate and a real FFI round-trip to pass in TRX."""

import argparse
import os
import xml.etree.ElementTree as ET


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trx", help="TRX report from the current native-enabled test run")
    args = parser.parse_args()
    if not os.environ.get("AIRCUE_CORE_DLL", "").strip():
        parser.exit(1, "Native test gate failed: AIRCUE_CORE_DLL must be configured.\n")

    try:
        root = ET.parse(args.trx).getroot()
    except (OSError, ET.ParseError) as error:
        parser.exit(1, f"Native test gate failed: cannot read TRX: {error}\n")

    ns = {"t": "http://microsoft.com/schemas/VisualStudio/TeamTest/2010"}
    required = {
        "AirCue.Core.Tests.CoreNativeAndFfiTests.ExplicitNativeLibraryMustLoadWhenConfigured": [],
        "AirCue.Core.Tests.CoreNativeAndFfiTests.LiveCptMapRespectsOriginSpanAndClamp": [],
    }
    definitions = {}
    for test in root.findall("./t:TestDefinitions/t:UnitTest", ns):
        method = test.find("t:TestMethod", ns)
        if method is not None:
            class_name = method.get("className", "").partition(",")[0].strip()
            definitions[test.get("id")] = f"{class_name}.{method.get('name', '')}"
    for result in root.findall("./t:Results/t:UnitTestResult", ns):
        name = definitions.get(result.get("testId"))
        if name in required:
            required[name].append(result.get("outcome", ""))

    failures = []
    for name, outcomes in required.items():
        if not outcomes or any(outcome != "Passed" for outcome in outcomes):
            failures.append(f"{name}: {', '.join(outcomes) or 'missing result'}")
    if failures:
        parser.exit(1, "Native test gate failed:\n" + "\n".join(failures) + "\n")
    print("Native test gate passed: configured library loaded and FFI round-trip executed.")


if __name__ == "__main__":
    main()
