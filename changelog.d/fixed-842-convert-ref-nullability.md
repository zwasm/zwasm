- **`any.convert_extern` and `extern.convert_any` keep a non-null operand
  non-null** (#842). They always gave the nullable `anyref` / `externref`, so a
  valid module that passed the result to a non-null parameter or block result
  was refused. The result is now nullable only when the operand is.
