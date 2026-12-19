import unittest

from scripts.check_gdscript_complexity import functions_in


class ComplexityTests(unittest.TestCase):
    def test_fifteen_passes_and_sixteen_fails_threshold(self) -> None:
        source = "func edge():\n" + "\tif true:\n\t\tpass\n" * 14
        self.assertEqual(functions_in(source)[0].score, 15)
        source += "func over():\n" + "\tif true:\n\t\tpass\n" * 15
        self.assertEqual(functions_in(source)[1].score, 16)

    def test_boolean_loops_matches_and_lambda_are_counted_once(self) -> None:
        source = """func main():
\tif a and b or c:
\t\tfor item in items:
\t\t\tmatch item:
\t\t\t\t1: pass
\t\t\t\t_: pass
\tvar callback = func():
\t\tif a: pass
"""
        scores = [item.score for item in functions_in(source)]
        self.assertEqual(scores, [6, 2])


if __name__ == "__main__":
    unittest.main()
