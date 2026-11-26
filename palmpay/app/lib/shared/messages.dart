/// Human text for server and offline-engine decline reasons.
const _reasons = {
  'unknown-id': 'No PalmPay account with that ID.',
  'need-more-digits': 'More than one customer shares those digits. Enter the last 6 digits of the phone number.',
  'ambiguous-id': 'That ID is ambiguous. Ask the customer to pay another way.',
  'not-enrolled': 'This customer has not enrolled a palm yet.',
  'palm-not-matched': 'Palm not recognised. Try again with the palm flat and well lit.',
  'pin-required': 'This amount needs the customer\'s PIN.',
  'pin-wrong': 'Wrong PIN.',
  'pin-locked': 'Too many wrong PINs. PIN payments are locked for 30 minutes.',
  'pin-not-set': 'The customer has not set a PIN, so payments above ₹500 are not possible.',
  'insufficient-funds': 'Not enough balance in the customer\'s wallet.',
  'replayed-probe': 'This scan was already used. Scan again.',
  'not-available-offline': 'This customer is not available for offline payment at this shop. Connect to the internet.',
  'over-offline-limit': 'Offline payments are limited to ₹500 per transaction.',
  'offline-balance-low': 'The customer\'s offline balance on this terminal is too low. Connect to the internet.',
  'bad-short-id': 'Enter 4 or 6 digits.',
};

String reasonText(String? code) => _reasons[code] ?? 'Payment declined${code == null ? '' : ' ($code)'}.';
