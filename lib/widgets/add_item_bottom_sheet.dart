import 'package:flutter/material.dart';
import 'package:orbitx/helper/frp_config.dart';

class AddItemBottomSheet extends StatefulWidget {
  const AddItemBottomSheet({required this.onItemAdded, super.key});

  final Future<void> Function(String, String, int, ProxyType) onItemAdded;

  @override
  State<AddItemBottomSheet> createState() => _AddItemBottomSheetState();
}

class _AddItemBottomSheetState extends State<AddItemBottomSheet> {
  final _formKey = GlobalKey<FormState>();
  final _addressController = TextEditingController();
  final _portController = TextEditingController();
  final _nameController = TextEditingController();
  ProxyType _selectedProxyType = ProxyType.tcp;

  void _submitData() {
    if (!_formKey.currentState!.validate()) return;

    widget.onItemAdded(
      _nameController.text,
      _addressController.text,
      int.parse(_portController.text),
      _selectedProxyType,
    );
    Navigator.of(context).pop();
  }

  @override
  void dispose() {
    _addressController.dispose();
    _portController.dispose();
    _nameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey[300],
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 24),
              const Text(
                'Add New Entry',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFF1E293B),
                ),
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _nameController,
                decoration: InputDecoration(
                  labelText: 'Server Name',
                  prefixIcon: const Icon(Icons.label, size: 20),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                validator: (value) => value == null || value.isEmpty
                    ? 'Please enter a server name'
                    : null,
              ),
              const SizedBox(height: 20),
              TextFormField(
                controller: _addressController,
                textCapitalization: TextCapitalization.sentences,
                decoration: InputDecoration(
                  labelText: '192.168.0.44:8080',
                  prefixIcon: const Icon(Icons.link, size: 20),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                validator: (value) =>
                    value == null ||
                        value.trim().isEmpty ||
                        !value.contains(':')
                    ? 'e.g., 192.168.0.44:8080'
                    : null,
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _portController,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: 'Port',
                  prefixIcon: const Icon(Icons.tag, size: 20),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                validator: (value) =>
                    value == null ||
                        value.isEmpty ||
                        int.tryParse(value) == null
                    ? 'Please enter a port number'
                    : null,
              ),
              const SizedBox(height: 16),
              DropdownButtonFormField<ProxyType>(
                initialValue: _selectedProxyType,
                hint: const Text('Select Proxy Type'),
                items: ProxyType.values
                    .map(
                      (type) => DropdownMenuItem(
                        value: type,
                        child: Text(type.name.toUpperCase()),
                      ),
                    )
                    .toList(),
                validator: (value) =>
                    value == null ? 'Please select a proxy type' : null,
                onChanged: (newValue) {
                  if (newValue != null) {
                    setState(() => _selectedProxyType = newValue);
                  }
                },
              ),
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: _submitData,
                icon: const Icon(Icons.add_circle_outline, size: 20),
                label: const Text(
                  'Add to List',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF6366F1),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  elevation: 0,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
