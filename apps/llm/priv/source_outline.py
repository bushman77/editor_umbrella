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


SCOPE_NODES = {
    'namespace_declaration', 'class_declaration', 'interface_declaration',
    'record_declaration', 'struct_declaration', 'enum_declaration',
    'class_specifier', 'struct_specifier', 'trait_item', 'impl_item',
    'mod_item', 'module', 'class', 'struct', 'trait', 'enum',
    'method_declaration', 'function_declaration', 'function_definition',
    'method_definition', 'function_item', 'method',
}


def result_node(line, end_line, kind, name, scope):
    qualified = '.'.join([*scope, name]) if name else ''
    return {'line': line, 'end_line': end_line, 'kind': kind, 'name': name,
            'scope': '.'.join(scope), 'qualified_name': qualified}


def python_nodes(source):
    root = ast.parse(source.decode('utf-8'))

    def visit(node, scope):
        for child in ast.iter_child_nodes(node):
            child_scope = scope
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                kind = type(child).__name__
                yield result_node(child.lineno, getattr(child, 'end_lineno', child.lineno),
                                  kind, child.name, scope)
                child_scope = [*scope, child.name]
            elif isinstance(child, ast.Call):
                name = getattr(child.func, 'id', getattr(child.func, 'attr', ''))
                yield result_node(child.lineno, getattr(child, 'end_lineno', child.lineno),
                                  'call', name, scope)
            elif isinstance(child, (ast.Import, ast.ImportFrom)):
                module = getattr(child, 'module', None)
                for alias in child.names:
                    item = result_node(child.lineno, getattr(child, 'end_lineno', child.lineno),
                                       'import', alias.name, scope)
                    if module:
                        item['imported_from'] = module
                    yield item
            yield from visit(child, child_scope)

    yield from visit(root, [])


def tree_nodes(root):
    def visit(node, scope):
        kind = node.type
        name = None
        emitted_kind = kind
        if kind in DECL:
            name_node = node.child_by_field_name('name') or node.child_by_field_name('declarator')
            while name_node and name_node.child_by_field_name('declarator'):
                name_node = name_node.child_by_field_name('declarator')
            name = name_node.text.decode('utf-8') if name_node else None
        elif kind in ('invocation_expression', 'call_expression', 'method_invocation', 'call'):
            name_node = node.child_by_field_name('function') or node.child_by_field_name('name')
            name = name_node.text.decode('utf-8') if name_node else None
            emitted_kind = 'call'
        elif kind == 'using_directive' and node.named_child_count:
            name = node.named_children[-1].text.decode('utf-8')
            emitted_kind = 'import'
        if name and len(name.encode('utf-8')) <= 96:
            yield result_node(node.start_point.row + 1, node.end_point.row + 1,
                              emitted_kind, name, scope)
        child_scope = [*scope, name] if name and kind in SCOPE_NODES else scope
        for child in node.named_children:
            yield from visit(child, child_scope)

    yield from visit(root, [])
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
    symbols = [symbol for symbol in nodes
               if re.fullmatch(r'[\w.$:@]{1,96}', symbol['name'] or '')]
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
