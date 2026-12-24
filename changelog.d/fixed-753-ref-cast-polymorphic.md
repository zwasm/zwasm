- **`ref.cast` in unreachable code is followed by its target type** (#753).
  After an `unreachable` it was followed by a value of any type, so a module
  such as `unreachable; ref.cast (ref i31); i32.eqz` validated.
