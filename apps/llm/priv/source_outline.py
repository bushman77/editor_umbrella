"""Parse bounded stdin only. Never import or run the inspected project."""
import ast
import importlib
import json
import re
import sys

GRAMMARS = {
    'csharp': 'c_sharp', 'c_sharp': 'c_sharp', 'cpp': 'cpp', 'c': 'c',
    'rust': 'rust', 'go': 'go', 'java': 'java', 'javascript': 'javascript',
    'typescript': 'typescript', 'tsx': 'typescript', 'jsx': 'javascript',
    'ruby': 'ruby', 'bash': 'bash', 'lua': 'lua', 'kotlin': 'kotlin',
}
DECL = set('''class_declaration namespace_declaration interface_declaration
record_declaration struct_declaration enum_declaration constructor_declaration
method_declaration property_declaration function_declaration function_definition
method_definition function_item struct_item trait_item enum_item mod_item
class_specifier struct_specifier type_spec method class module'''.split())


def python_nodes(source):
    for node in ast.walk(ast.parse(source.decode('utf-8'))):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            yield node.lineno, type(node).__name__, node.name
        elif isinstance(node, ast.Call):
            yield node.lineno, 'call', getattr(node.func, 'id', getattr(node.func, 'attr', ''))
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            for alias in node.names:
                yield node.lineno, 'import', alias.name


def tree_nodes(root):
    stack = [root]
    while stack:
        node = stack.pop()
        stack.extend(reversed(node.named_children))
        kind = node.type
        if kind in DECL:
            name = node.child_by_field_name('name') or node.child_by_field_name('declarator')
            while name and name.child_by_field_name('declarator'):
                name = name.child_by_field_name('declarator')
        elif kind in ('invocation_expression', 'call_expression', 'method_invocation', 'call'):
            name = node.child_by_field_name('function') or node.child_by_field_name('name')
            kind = 'call'
        elif kind == 'using_directive' and node.named_child_count:
            name = node.named_children[-1]
        else:
            continue
        if name and name.end_byte - name.start_byte <= 96:
            yield name.start_point.row + 1, kind, name.text.decode('utf-8')


def outline(language, source):
    if language == 'python':
        parser, nodes = 'python-ast', python_nodes(source)
    else:
        grammar = GRAMMARS[language]
        from tree_sitter import Language, Parser
        module = importlib.import_module('tree_sitter_' + grammar)
        factory = 'language_' + language if grammar == 'typescript' else 'language'
        root = Parser(Language(getattr(module, factory)())).parse(source).root_node
        parser = 'tree-sitter-' + language + ('-partial' if root.has_error else '')
        nodes = tree_nodes(root)
    symbols = [{'line': line, 'kind': kind, 'name': name}
               for line, kind, name in nodes if re.fullmatch(r'[\w.$:@]{1,96}', name)]
    symbols.sort(key=lambda symbol: (symbol['kind'] == 'call', symbol['line']))
    return {'parser': parser, 'symbols': symbols[:80],
            'symbols_extracted': len(symbols),
            'symbols_rejected': max(0, len(symbols) - 80)}


if __name__ == '__main__':
    try:
        size = int(sys.argv[2])
        if not 0 <= size <= 65536:
            raise ValueError
        data = sys.stdin.buffer.read(size)
        if len(data) != size:
            raise ValueError
        result = outline(sys.argv[1], data)
    except ImportError as error:
        result = {'parser': 'lexical', 'parser_available': False,
                  'fallback_reason': 'missing_parser_dependency:' + type(error).__name__, 'symbols': []}
    except KeyError as error:
        result = {'parser': 'lexical', 'parser_available': False,
                  'fallback_reason': 'unsupported_language:' + str(error), 'symbols': []}
    except (SyntaxError, ValueError, TypeError, AttributeError, RecursionError) as error:
        result = {'parser': 'lexical', 'parser_available': False,
                  'fallback_reason': 'parser_failed:' + type(error).__name__, 'symbols': []}
    print(json.dumps(result))
