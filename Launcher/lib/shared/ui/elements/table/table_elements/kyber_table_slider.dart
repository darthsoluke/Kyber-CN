import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:kyber_launcher/core/config/colors.dart';

class KyberTableSlider extends StatefulWidget {
  const KyberTableSlider({
    required this.min,
    required this.max,
    required this.value,
    required this.hover,
    super.key,
    this.onChanged,
  });

  final int min;
  final int max;
  final int value;
  final bool hover;
  final void Function(int value)? onChanged;

  @override
  State<KyberTableSlider> createState() => _KyberTableSliderState();
}

class _KyberTableSliderState extends State<KyberTableSlider> {
  bool dragging = false;
  bool focused = false;

  bool get disabled => widget.onChanged == null || widget.max <= widget.min;

  double get totalWidth {
    if (widget.max <= widget.min) {
      return 0;
    }
    return ((widget.value - widget.min) / (widget.max - widget.min)).clamp(
      0,
      1,
    );
  }

  void _setValue(int value) {
    if (disabled) {
      return;
    }
    widget.onChanged?.call(value.clamp(widget.min, widget.max));
  }

  void _setValueFromPointer(double x, double width) {
    if (disabled || width <= 0) {
      return;
    }
    final fraction = (x / width).clamp(0.0, 1.0);
    final value = widget.min + (fraction * (widget.max - widget.min)).round();
    _setValue(value);
  }

  @override
  Widget build(BuildContext context) {
    final highlighted = widget.hover || dragging || focused;
    return Semantics(
      enabled: !disabled,
      value: widget.value.toString(),
      increasedValue: widget.value < widget.max
          ? (widget.value + 1).toString()
          : null,
      decreasedValue: widget.value > widget.min
          ? (widget.value - 1).toString()
          : null,
      onIncrease: disabled || widget.value >= widget.max
          ? null
          : () => _setValue(widget.value + 1),
      onDecrease: disabled || widget.value <= widget.min
          ? null
          : () => _setValue(widget.value - 1),
      child: FocusableActionDetector(
        enabled: !disabled,
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.arrowLeft):
              _DecreaseSliderIntent(),
          SingleActivator(LogicalKeyboardKey.arrowDown):
              _DecreaseSliderIntent(),
          SingleActivator(LogicalKeyboardKey.arrowRight):
              _IncreaseSliderIntent(),
          SingleActivator(LogicalKeyboardKey.arrowUp): _IncreaseSliderIntent(),
          SingleActivator(LogicalKeyboardKey.home): _MinimumSliderIntent(),
          SingleActivator(LogicalKeyboardKey.end): _MaximumSliderIntent(),
        },
        actions: <Type, Action<Intent>>{
          _DecreaseSliderIntent: CallbackAction<_DecreaseSliderIntent>(
            onInvoke: (_) {
              _setValue(widget.value - 1);
              return null;
            },
          ),
          _IncreaseSliderIntent: CallbackAction<_IncreaseSliderIntent>(
            onInvoke: (_) {
              _setValue(widget.value + 1);
              return null;
            },
          ),
          _MinimumSliderIntent: CallbackAction<_MinimumSliderIntent>(
            onInvoke: (_) {
              _setValue(widget.min);
              return null;
            },
          ),
          _MaximumSliderIntent: CallbackAction<_MaximumSliderIntent>(
            onInvoke: (_) {
              _setValue(widget.max);
              return null;
            },
          ),
        },
        onShowFocusHighlight: (value) => setState(() => focused = value),
        child: LayoutBuilder(
          builder: (context, constraints) => SizedBox(
            height: 34,
            child: Listener(
              onPointerDown: disabled
                  ? null
                  : (event) {
                      _setValueFromPointer(
                        event.localPosition.dx,
                        constraints.maxWidth,
                      );
                      setState(() => dragging = true);
                    },
              onPointerCancel: disabled
                  ? null
                  : (_) => setState(() => dragging = false),
              onPointerUp: disabled
                  ? null
                  : (_) => setState(() => dragging = false),
              onPointerMove: disabled
                  ? null
                  : (event) {
                      if (dragging) {
                        _setValueFromPointer(
                          event.localPosition.dx,
                          constraints.maxWidth,
                        );
                      }
                    },
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Container(
                      decoration: const BoxDecoration(
                        color: kWhiteBackgroundColor,
                        borderRadius: BorderRadius.all(Radius.circular(3)),
                      ),
                    ),
                  ),
                  AnimatedFractionallySizedBox(
                    duration: const Duration(milliseconds: 50),
                    curve: Curves.easeOutCubic,
                    widthFactor: totalWidth,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      decoration: BoxDecoration(
                        borderRadius: const BorderRadius.all(
                          Radius.circular(3),
                        ),
                        color: highlighted ? kActiveColor : kInactiveColor,
                        boxShadow: [
                          if (highlighted)
                            BoxShadow(
                              color: kActiveColor.withValues(alpha: .15),
                              blurRadius: 20,
                              spreadRadius: 5,
                            ),
                        ],
                      ),
                    ),
                  ),
                  //Positioned.fill(
                  //  child: Center(
                  //    child: Text(
                  //      widget.value.toString(),
                  //      style: const TextStyle(
                  //        fontFamily: FontFamily.battlefrontUI,
                  //        fontSize: 20,
                  //      ),
                  //    ),
                  //  ),
                  //),
                  Positioned.fill(
                    child: ShaderMask(
                      shaderCallback: (bounds) {
                        return LinearGradient(
                          colors: <Color>[
                            kWhiteBackgroundColor,
                            if (highlighted) kActiveColor else kInactiveColor,
                          ],
                          stops: <double>[totalWidth, totalWidth],
                        ).createShader(bounds);
                      },
                      blendMode: BlendMode.srcIn,
                      child: Container(
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        alignment: Alignment.center,
                        child: Text(
                          widget.value.toString(),
                          style: TextStyle(
                            fontSize: 18,
                            shadows: highlighted
                                ? [
                                    Shadow(
                                      color: kActiveColor.withValues(alpha: .5),
                                      blurRadius: 10,
                                    ),
                                  ]
                                : null,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DecreaseSliderIntent extends Intent {
  const _DecreaseSliderIntent();
}

class _IncreaseSliderIntent extends Intent {
  const _IncreaseSliderIntent();
}

class _MinimumSliderIntent extends Intent {
  const _MinimumSliderIntent();
}

class _MaximumSliderIntent extends Intent {
  const _MaximumSliderIntent();
}
