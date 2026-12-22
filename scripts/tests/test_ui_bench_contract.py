"""The same registry assertions run through each platform's own benchmark fixture."""
from typing import Any


class RegistryCases:
    def test_quality_identity_stamps_schema_v3(self: Any) -> None:
        result = self.run_checker(self.expected_order, evidence=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        record = self.last_manifest["historyRecord"]
        self.assertEqual(record["schemaVersion"], 3)
        for take in record["takes"]:
            self.assertEqual(take["qualityRegistryOutcome"], "pass")
            self.assertEqual(
                take["qualityRegistryRequiredGates"],
                ["codec_behavior", "persisted_wav", "streaming_continuity", "terminal", "token_cap"],
            )

    def test_rows_without_registry_notes_publish_schema_v2(self: Any) -> None:
        def strip(rows: list[dict]) -> None:
            for row in rows:
                row["notes"].pop("quality_registry_outcome")
                row["notes"].pop("quality_registry_required_gates")

        result = self.run_checker(self.expected_order, strip, evidence=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        record = self.last_manifest["historyRecord"]
        self.assertEqual(record["schemaVersion"], 2)
        self.assertTrue(all("qualityRegistryOutcome" not in take for take in record["takes"]))

    def test_mixed_registry_identity_refuses_partial_v3(self: Any) -> None:
        def strip_first(rows: list[dict]) -> None:
            rows[0]["notes"].pop("quality_registry_outcome")
            rows[0]["notes"].pop("quality_registry_required_gates")

        result = self.run_checker(self.expected_order, strip_first, evidence=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing a partial schema-v3 record", result.stdout + result.stderr)
