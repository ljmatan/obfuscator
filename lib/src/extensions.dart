import 'package:analyzer/dart/element/element.dart' as analyzer_element;

/// Extension methods used to reduce the many semantic models the analyzer may
/// hand out for a single written identifier down to one canonical element.
///
/// Rewriting an identifier is only correct if every occurrence of a name maps to
/// the same element, so the following views are collapsed:
///
/// - Substituted members of generic types, back onto their declaration.
/// - Getters and setters, onto the field or variable inducing them, since a
///   field and its accessors always share one written name.
/// - Initialising formals (`this.value`) onto the field they initialise, and
///   super parameters (`super.value`) onto the parameter they forward to, since
///   the language requires those names to match.
///
extension ElementExt on analyzer_element.Element {
  /// The single element every occurrence of this identifier is attributed to.
  ///
  analyzer_element.Element get canonicalElement {
    var element = baseElement;
    // Bounded so that a malformed super parameter chain cannot loop forever.
    for (int depth = 0; depth < 32; depth++) {
      if (element is analyzer_element.PropertyAccessorElement) {
        final variable = element.variable.baseElement;
        if (variable == element) break;
        element = variable;
        continue;
      }
      if (element is analyzer_element.FieldFormalParameterElement) {
        final field = element.field?.baseElement;
        if (field == null) break;
        element = field;
        continue;
      }
      if (element is analyzer_element.SuperFormalParameterElement) {
        final superParameter = element.superConstructorParameter?.baseElement;
        if (superParameter == null) break;
        element = superParameter;
        continue;
      }
      break;
    }
    return element;
  }

  /// Whether the element is declared by the given [library].
  ///
  bool isDeclaredIn(
    analyzer_element.LibraryElement? library,
  ) {
    final elementLibrary = this.library;
    return elementLibrary != null && library != null && elementLibrary == library;
  }
}

/// Extension methods for reading the members declared by a type.
///
extension InstanceElementExt on analyzer_element.InstanceElement {
  /// Every field, getter, setter, and method declared by this type.
  ///
  /// Constructors are excluded: they are not inherited, so they never take part
  /// in the name groups formed along a type hierarchy.
  ///
  Iterable<analyzer_element.Element> get declaredMembers {
    return <analyzer_element.Element>[
      ...fields,
      ...getters,
      ...setters,
      ...methods,
    ];
  }
}

/// Extension methods for the metadata (annotations) associated with a declaration.
///
extension MetadataExt on analyzer_element.Metadata {
  /// Whether the declaration carries the `override` annotation.
  ///
  bool get isOverriden {
    return hasOverride;
  }
}
